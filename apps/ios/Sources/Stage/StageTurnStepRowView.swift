import SwiftUI
import UIKit

struct StepRowView: View, Equatable {
    let selectedHostId: String?
    var activeCwd: String = ""
    let actions: StageTurnActions
    let item: FfiTimelineItem
    var autoExpandOnAppear: Bool = false
    var autoExpandError: Bool = false
    var isActivelyThinking: Bool = false
    var isLiveActive: Bool = false
    var livePendingPermissionIds: Set<String>? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isDetailExpanded = false
    @State private var copiedStepDetail = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    static func == (lhs: StepRowView, rhs: StepRowView) -> Bool {
        lhs.actions === rhs.actions
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.autoExpandOnAppear == rhs.autoExpandOnAppear
            && lhs.autoExpandError == rhs.autoExpandError
            && lhs.isActivelyThinking == rhs.isActivelyThinking
            && lhs.isLiveActive == rhs.isLiveActive
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.item == rhs.item
    }

    private var resolvedCwd: String {
        activeCwd.isEmpty ? actions.activeCwd : activeCwd
    }

    private var shouldAutoExpandFailedTool: Bool {
        guard autoExpandError, case let .toolCall(_, _, status, _, _, _, descriptor, _, _) = item else {
            return false
        }
        let isFailed = descriptor?.isFailed ?? (status == .failed)
        let isDenied = descriptor?.isDenied ?? (status == .denied)
        return isFailed || isDenied
    }

    var body: some View {
        Group {
            switch item {
            case let .assistantThinking(_, _, text, headline, _):
                thinkingStepRow(text: text, headline: headline)

            case let .assistantMessage(_, _, text, _, blocks, _):
                intermediateMessageRow(text: text, blocks: blocks)

            case let .permissionRequest(_, _, title, _, _, _, resolvedDecision, _, _, _, _):
                resolvedPermissionRow(title: title, resolvedDecision: resolvedDecision)

            case let .questionRequest(_, _, questions, _, _):
                resolvedQuestionRow(count: questions.count)

            case let .toolCall(_, _, status, summaryTitle, previewBody, detail, stepDescriptor, diffFiles, _):
                let descriptor = stepDescriptor
                toolStepRow(
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )

            case let .notice(_, level, message, retry, _):
                TurnNoticeRow(level: level, message: message, retry: retry)
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)

            case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs):
                let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                let resolvedBody = cleanText ?? text
                if visibility == .hidden {
                    EmptyView()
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
                        deliveryStatus: deliveryStatus
                    )
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)
                } else {
                    let isPermissionStillLive: Bool = {
                        guard let perm = permissionContext else { return false }
                        if let liveSet = livePendingPermissionIds {
                            let host = (perm.childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                                ? (perm.childHostId ?? "")
                                : (actions.currentHostId ?? selectedHostId ?? "")
                            return liveSet.contains("\(host)::\(perm.childAgentId)::\(perm.permissionRequestId)")
                        }
                        return actions.isChildPermissionStillLive(perm, fallbackHostId: selectedHostId)
                    }()
                    AgentMessageCardView(
                        selectedHostId: selectedHostId,
                        actions: actions,
                        kind: kind,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceHostId: resolvedSourceHostId,
                        sourceTitle: resolvedSourceTitle,
                        event: displayEvent ?? event,
                        text: resolvedBody,
                        permissionContext: permissionContext,
                        isPermissionStillLive: isPermissionStillLive,
                        deliveryStatus: deliveryStatus,
                        queuedAtMs: queuedAtMs,
                        dispatchedAtMs: dispatchedAtMs,
                        settledAtMs: settledAtMs,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)
                }

            case .userPrompt:
                EmptyView()
            }
        }
        .onAppear {
            if autoExpandOnAppear || shouldAutoExpandFailedTool {
                isDetailExpanded = true
            }
        }
        .onChange(of: autoExpandOnAppear) { _, shouldExpand in
            if shouldExpand {
                isDetailExpanded = true
            }
        }
        .onChange(of: shouldAutoExpandFailedTool) { _, shouldExpand in
            if shouldExpand {
                isDetailExpanded = true
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Thinking Step Row

    private func thinkingStepRow(text: String, headline: String) -> some View {
        let cleanBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let canExpand = !cleanBody.isEmpty
        let titleText = isActivelyThinking
            ? OrbitL10n.tr("Thinking…")
            : OrbitFormatters.formatThoughtSummaryLabel(durationMs: nil, thoughtCount: 1).label
        let rowHeader = HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.thinkingSymbol,
                isActive: isActivelyThinking,
                color: isActivelyThinking ? palette.fgSecondary : palette.fgMuted
            )
            .frame(width: 16, alignment: .center)

            Text(titleText)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(isActivelyThinking ? palette.fgSecondary : palette.fgPrimary.opacity(0.78))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            if canExpand {
                StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: canExpand ? OrbitSpacing.hitTarget : OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())

        let a11yLabel = titleText

        return VStack(alignment: .leading, spacing: 0) {
            if canExpand {
                Button {
                    actions.hapticLight()
                    let nextExpanded = !isDetailExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isDetailExpanded = nextExpanded
                    }
                } label: {
                    rowHeader
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11yLabel)
                .accessibilityValue(isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                .zIndex(1)
            } else {
                rowHeader
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(a11yLabel)
            }

            if isDetailExpanded && canExpand {
                let bodyKey = ThinkingRenderCache.cacheKey(
                    for: cleanBody,
                    isDark: palette.isDark,
                    dynamicTypeSize: dynamicTypeSize
                )
                let bodyAttr = ThinkingRenderCache.attributedString(
                    for: cleanBody,
                    isDark: palette.isDark,
                    dynamicTypeSize: dynamicTypeSize,
                    foregroundColor: UIColor(palette.fgSecondary)
                )
                OrbitSelectableTextView(
                    attributedText: bodyAttr,
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: bodyKey
                )
                .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    OrbitHairline(axis: .vertical)
                        .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                        .padding(.vertical, 3)
                        .allowsHitTesting(false)
                }
                .padding(.top, 1)
                .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
            }
        }
    }

    // MARK: - Intermediate Assistant Message Row

    @ViewBuilder
    private func intermediateMessageRow(text: String, blocks: [FfiRichBlock]) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let singleLinePreview = orbitCollapseWhitespace(trimmed)
            let isCompactSingleLine = !trimmed.contains("\n") && singleLinePreview.count <= 120

            if isCompactSingleLine {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "text.bubble")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 16, alignment: .center)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    Text(trimmed)
                        .orbitSubheadStyle()
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
                .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        actions.hapticLight()
                        let nextExpanded = !isDetailExpanded
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isDetailExpanded = nextExpanded
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "text.bubble")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 16, alignment: .center)
                                .accessibilityHidden(true)

                            Text(singleLinePreview)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)

                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(singleLinePreview)
                    .accessibilityValue(isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                    .zIndex(1)

                    if isDetailExpanded {
                        RichMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            workspaceCwd: resolvedCwd,
                            mediaHostId: actions.currentHostId ?? selectedHostId,
                            onOpenFileLink: { target in
                                actions.openWorkspaceFiles(
                                    initialPath: target.path,
                                    line: target.line,
                                    endLine: target.endLine
                                )
                            }
                        )
                        .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) {
                            OrbitHairline(axis: .vertical)
                                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                                .padding(.vertical, 3)
                                .allowsHitTesting(false)
                        }
                        .padding(.top, 1)
                        .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                        .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            }
        }
    }

    // MARK: - Resolved Permission & Question Rows

    private func resolvedPermissionRow(title: String, resolvedDecision: String?) -> some View {
        let rawDecision = resolvedDecision ?? "resolved"
        let lowerDecision = rawDecision.lowercased()
        let denied = lowerDecision.contains("deny")
            || lowerDecision.contains("reject")
            || lowerDecision.contains("decline")
        let formattedDecision = OrbitFormatters.decisionLabel(rawDecision)

        return HStack(spacing: 8) {
            Image(systemName: denied ? "exclamationmark.triangle" : "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(denied ? palette.danger : palette.direct)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)

            Text("\(title) · \(formattedDecision)")
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func resolvedQuestionRow(count: Int) -> some View {
        let label = count == 1
            ? OrbitL10n.tr("Answered 1 clarifying question")
            : OrbitL10n.fmt("Answered %d clarifying questions", count)
        return HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.primary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)

            Text(label)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Tool Call Step Row

    private func toolStepRow(
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        let isFailed = descriptor?.isFailed ?? (status == .failed)
        let isDenied = descriptor?.isDenied ?? (status == .denied)
        let isRunning = isLiveActive && (descriptor?.isRunning ?? (status == .running))
        let localizedStep = OrbitStageLocalization.localizedToolStep(
            status: status,
            isRunning: isRunning,
            isFailed: isFailed,
            isDenied: isDenied,
            summaryTitle: summaryTitle,
            detail: detail,
            descriptor: descriptor,
            cwd: resolvedCwd
        )
        let verb = localizedStep.verb
        let target = localizedStep.target
        let secondaryMeta = localizedStep.secondaryMeta
        let isError = isFailed || isDenied
        let additions = descriptor?.additions ?? 0
        let deletions = descriptor?.deletions ?? 0
        let openPath = descriptor?.openPath
        let canOpenFileInDiff = openPath != nil && (descriptor?.kind == .fileEdit || descriptor?.kind == .fileCreate)
        let canOpenDirectImageRead = openPath.map {
            (descriptor?.kind == .fileRead) && OrbitPathLogic.isDirectImagePreviewPath($0)
        } ?? false
        let exitCodeForBadge: Int32? = {
            if descriptor?.kind == .shell, !isRunning, let code = descriptor?.exitCode, code != 0 {
                return code
            }
            return nil
        }()

        let hasInlineDiff: Bool = {
            if let first = diffFiles.first, !first.lines.isEmpty { return true }
            if case let .fileEdit(_, unified) = detail,
               let raw = unified?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return true
            }
            return false
        }()
        let descriptorExpandable = descriptor?.hasExpandableDetail ?? hasRichToolDetail(detail)
        let canExpand = descriptorExpandable && {
            if case .fileEdit = detail {
                return hasInlineDiff
            }
            return true
        }()
        let isInteractive = canExpand || canOpenFileInDiff || canOpenDirectImageRead
        let iconName = toolStepIcon(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)

        let a11yLabel: String = {
            var parts: [String] = []
            parts.append(target.isEmpty ? verb : "\(verb) \(target)")
            if isRunning {
                parts.append(OrbitL10n.tr("Running"))
            } else if isFailed {
                parts.append(OrbitL10n.tr("Failed"))
            } else if isDenied {
                parts.append(OrbitL10n.tr("Denied"))
            }
            if let code = exitCodeForBadge {
                parts.append(OrbitL10n.fmt("exit %d", Int(code)))
            }
            if additions > 0 { parts.append("+\(additions)") }
            if deletions > 0 { parts.append("-\(deletions)") }
            if let secondary = secondaryMeta, !secondary.isEmpty {
                parts.append(secondary)
            }
            return parts.joined(separator: ", ")
        }()

        let rowLabel = HStack(spacing: 8) {
            Group {
                if isRunning {
                    OrbitPulsingSymbolView(
                        systemName: iconName,
                        isActive: true,
                        color: palette.fgSecondary
                    )
                } else if isError {
                    Image(systemName: OrbitStageParityLogic.failureSymbol)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.danger)
                } else {
                    Image(systemName: iconName)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .frame(width: 16, alignment: .center)
            .accessibilityHidden(true)

            Text(verb)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(
                    isFailed ? palette.danger :
                    isDenied ? palette.warning :
                    palette.fgPrimary.opacity(0.78)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            if !target.isEmpty {
                Text(target)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(isRunning ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let secondaryMeta, !secondaryMeta.isEmpty {
                Text(secondaryMeta)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if additions > 0 || deletions > 0 {
                HStack(spacing: 4) {
                    if additions > 0 {
                        Text("+\(additions)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.added)
                            .monospacedDigit()
                    }
                    if deletions > 0 {
                        Text("-\(deletions)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.removed)
                            .monospacedDigit()
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            if let code = exitCodeForBadge {
                Text(OrbitL10n.fmt("exit %d", Int(code)))
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.danger)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }

            if canExpand && !(!isError && canOpenDirectImageRead) {
                StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: isInteractive ? OrbitSpacing.hitTarget : OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())

        return VStack(alignment: .leading, spacing: 0) {
            if isInteractive {
                Button {
                    if !isError, canOpenDirectImageRead, let path = openPath {
                        actions.hapticLight()
                        actions.openWorkspaceFiles(initialPath: path, line: nil, endLine: nil)
                    } else if canExpand {
                        actions.hapticLight()
                        let nextExpanded = !isDetailExpanded
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isDetailExpanded = nextExpanded
                        }
                    } else if canOpenFileInDiff, let path = openPath {
                        actions.hapticLight()
                        actions.openGitDiff(focusFilePath: path)
                    }
                } label: {
                    rowLabel
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11yLabel)
                .accessibilityValue(canExpand ? (isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed")) : "")
                .accessibilityHint(!canExpand && canOpenFileInDiff ? OrbitL10n.tr("Open Diff") : "")
                .zIndex(1)
            } else {
                rowLabel
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(a11yLabel)
            }

            if isDetailExpanded && canExpand {
                expandedToolDetailView(
                    summaryTitle: summaryTitle,
                    detail: detail,
                    previewBody: previewBody,
                    diffFiles: diffFiles,
                    isError: isError
                )
                .padding(.top, OrbitStepRailMetrics.detailTopPadding)
                .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
            }
        }
    }

    private func toolStepIcon(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> String {
        OrbitStageLocalization.toolIconSymbol(
            descriptor: descriptor,
            detail: detail,
            summaryTitle: summaryTitle
        )
    }

    @ViewBuilder
    private func expandedToolDetailView(
        summaryTitle: String,
        detail: FfiToolCallDetail,
        previewBody: String?,
        diffFiles: [FfiDiffFile],
        isError: Bool
    ) -> some View {
        switch detail {
        case let .fileEdit(path, unifiedDiff):
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                if !diffFiles.isEmpty {
                    ForEach(diffFiles, id: \.path) { df in
                        inlineDiffCard(df)
                    }
                } else if let raw = unifiedDiff, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = orbitPrefixLines(raw, limit: 16)
                    OrbitHorizontalOverflowScrollView(stretchesToViewport: true) {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(OrbitTypography.code(.regular))
                                    .foregroundStyle(rawDiffLineColor(line))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if preview.totalCount > 16 {
                                Text(OrbitL10n.fmt("… +%d more lines", preview.totalCount - 16))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                                    .padding(.top, OrbitSpacing.xs)
                            }
                        }
                        .padding(OrbitSpacing.sm)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }

                Button {
                    actions.hapticLight()
                    actions.openGitDiff(focusFilePath: path)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 12, weight: .medium))
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Open in Diff Review"))
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.vertical, 4)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.fmt("Inspect Full Diff for %@", OrbitFormatters.shortPath(path)))
            }

        case let .shell(command, cwd, exitCode, outputPreview):
            let out = (outputPreview ?? previewBody)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let meta: String? = {
                var parts: [String] = []
                if let cwd = cwd, !cwd.isEmpty {
                    parts.append("cwd: \(OrbitFormatters.compactPath(cwd))")
                }
                if let code = exitCode {
                    parts.append(OrbitL10n.fmt("exit %d", Int(code)))
                }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }()
            let copyText = [
                "$ \(command)",
                out
            ].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")

            monospacedStepSnippetCard(
                headerLine: "$ \(command)",
                metaLine: meta,
                bodyText: out,
                copyPayload: copyText,
                isError: isError
            )

        case let .fileRead(path, startLine, endLine):
            let rangeText: String = {
                if let s = startLine, let e = endLine {
                    return OrbitL10n.fmt("L%d–L%d", Int(clamping: s), Int(clamping: e))
                }
                if let s = startLine {
                    return OrbitL10n.fmt("from L%d", Int(clamping: s))
                }
                return OrbitL10n.tr("full file")
            }()
            let cleanPreview = previewBody?.trimmingCharacters(in: .whitespacesAndNewlines)
            let copyText: String = {
                if let cleanPreview, !cleanPreview.isEmpty {
                    return "\(path) (\(rangeText))\n\(cleanPreview)"
                }
                return path
            }()

            monospacedStepSnippetCard(
                headerLine: path,
                metaLine: rangeText,
                bodyText: cleanPreview,
                copyPayload: copyText,
                isError: isError
            )

        case let .search(query, scope):
            let header = scope.map { OrbitL10n.fmt("%@ in %@", query, $0) } ?? query
            let cleanPreview = previewBody?.trimmingCharacters(in: .whitespacesAndNewlines)
            let copyText: String = {
                if let cleanPreview, !cleanPreview.isEmpty {
                    return "\(header)\n\(cleanPreview)"
                }
                return header
            }()

            monospacedStepSnippetCard(
                headerLine: header,
                metaLine: OrbitL10n.tr("Search query"),
                bodyText: cleanPreview,
                copyPayload: copyText,
                isError: isError
            )

        case let .subagent(_, role, promptPreview):
            let cleanPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedRole = role.isEmpty ? OrbitL10n.tr("Subagent") : role
            monospacedStepSnippetCard(
                headerLine: resolvedRole,
                metaLine: nil,
                bodyText: cleanPrompt.isEmpty ? previewBody : cleanPrompt,
                copyPayload: cleanPrompt.isEmpty ? resolvedRole : "\(resolvedRole)\n\(cleanPrompt)",
                isError: isError
            )

        case let .generic(toolName, argumentsJson):
            let bodyText = (previewBody?.isEmpty == false ? previewBody : argumentsJson)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let header = toolName.isEmpty ? summaryTitle : toolName
            let copyText: String = {
                if let bodyText, !bodyText.isEmpty {
                    return "\(header)\n\(bodyText)"
                }
                return header
            }()
            monospacedStepSnippetCard(
                headerLine: header,
                metaLine: nil,
                bodyText: bodyText,
                copyPayload: copyText,
                isError: isError
            )
        }
    }

    private func monospacedStepSnippetCard(
        headerLine: String,
        metaLine: String?,
        bodyText: String?,
        copyPayload: String,
        isError: Bool = false
    ) -> some View {
        let preview: (lines: [String], totalCount: Int) = {
            guard let raw = bodyText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return ([], 0)
            }
            return orbitPrefixLines(raw, limit: 14)
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerLine)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if let meta = metaLine, !meta.isEmpty {
                        Text(meta)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                    }
                }
                .padding(.vertical, 7)

                Spacer(minLength: OrbitSpacing.xs)

                Button {
                    copyStepSnippet(copyPayload)
                } label: {
                    Image(systemName: copiedStepDetail ? "checkmark" : "square.on.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copiedStepDetail ? palette.direct : palette.fgMuted)
                        .orbitSymbolReplaceTransition()
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Copy Step Output"))
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)

            if !preview.lines.isEmpty {
                OrbitHairline()

                OrbitHorizontalOverflowScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if preview.totalCount > 14 {
                            Text(OrbitL10n.fmt("… +%d more lines", preview.totalCount - 14))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                                .padding(.top, 2)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isError ? palette.danger.opacity(palette.isDark ? 0.10 : 0.05) : palette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isError ? palette.danger.opacity(0.32) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func copyStepSnippet(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        actions.refreshPasteboardAvailability()
        actions.hapticLight()
        actions.showToast(OrbitL10n.tr("Copied step details"))
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copiedStepDetail = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copiedStepDetail = false
            }
        }
    }

    private func inlineDiffCard(_ diffFile: FfiDiffFile) -> some View {
        let capped = Array(diffFile.lines.prefix(16))
        return OrbitHorizontalOverflowScrollView(stretchesToViewport: true) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(capped.enumerated()), id: \.offset) { _, line in
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        Text(line.newLine.map(String.init) ?? line.oldLine.map(String.init) ?? "")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                            .frame(width: 28, alignment: .trailing)
                            .accessibilityHidden(true)

                        Text(inlineDiffPrefix(line.kind))
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(diffLineTextColor(line.kind))
                            .frame(width: 10, alignment: .center)

                        Text(line.content.isEmpty ? " " : line.content)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(diffLineTextColor(line.kind))
                            .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, OrbitSpacing.sm)
                    .padding(.vertical, 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(diffLineBgColor(line.kind))
                }

                if diffFile.lines.count > 16 {
                    Text(OrbitL10n.fmt("… +%d more lines", diffFile.lines.count - 16))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.top, OrbitSpacing.xs)
                }
            }
            .padding(.vertical, OrbitSpacing.xs)
        }
        .background(palette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func inlineDiffPrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .meta: return ""
        case .context: return " "
        }
    }

    private func diffLineTextColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.primary
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private func diffLineBgColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added.opacity(palette.isDark ? 0.14 : 0.10)
        case .removed: return palette.removed.opacity(palette.isDark ? 0.14 : 0.10)
        case .hunkHeader: return palette.primary.opacity(palette.isDark ? 0.10 : 0.08)
        case .meta, .context: return Color.clear
        }
    }

    private func rawDiffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return palette.added
        } else if line.hasPrefix("-") && !line.hasPrefix("---") {
            return palette.removed
        } else if line.hasPrefix("@@") {
            return palette.primary
        }
        return palette.fgSecondary
    }

    private func fallbackVerb(for detail: FfiToolCallDetail) -> String {
        switch detail {
        case .shell: return OrbitL10n.tr("Ran")
        case .fileRead: return OrbitL10n.tr("Read")
        case .fileEdit: return OrbitL10n.tr("Edited")
        case .search: return OrbitL10n.tr("Searched")
        case .subagent: return OrbitL10n.tr("Delegated")
        case let .generic(toolName, _): return toolName
        }
    }

    private func hasRichToolDetail(_ detail: FfiToolCallDetail) -> Bool {
        switch detail {
        case .shell, .fileEdit, .subagent:
            return true
        case .fileRead, .search:
            return true
        case let .generic(_, args):
            return !args.isEmpty
        }
    }
}
