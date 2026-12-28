import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Individual Step Row Inside the Vertical Trace Rail

struct OrbitMacStepItemRow: View, Equatable {
    static let maxShellPreviewBytes = 24_576
    static let maxShellPreviewLines = 400

    let item: FfiTimelineItem
    let cwd: String
    let density: OrbitPlatformDensity
    let isActivelyThinking: Bool
    var thoughtDurationMs: Int64? = nil
    let autoExpandError: Bool
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]
    let onAskSideQuestion: ((String) -> Void)?

    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var isExpanded: Bool
    @State var userManuallyToggled: Bool = false
    @State var showFullShellOutput: Bool = false
    @State var isRowHovered: Bool = false

    init(
        item: FfiTimelineItem,
        cwd: String,
        density: OrbitPlatformDensity,
        isActivelyThinking: Bool,
        thoughtDurationMs: Int64? = nil,
        autoExpandError: Bool,
        highlightQuery: String,
        router: OrbitMacStageActionRouter,
        liveSubagents: [OrbitOverviewSubagentItem],
        subagentEntries: [FfiSessionSubagentEntry],
        onAskSideQuestion: ((String) -> Void)?
    ) {
        self.item = item
        self.cwd = cwd
        self.density = density
        self.isActivelyThinking = isActivelyThinking
        self.thoughtDurationMs = thoughtDurationMs
        self.autoExpandError = autoExpandError
        self.highlightQuery = highlightQuery
        self.router = router
        self.liveSubagents = liveSubagents
        self.subagentEntries = subagentEntries
        self.onAskSideQuestion = onAskSideQuestion
        let initialFailed: Bool = {
            if case let .toolCall(_, _, status, _, _, _, _, _, _) = item {
                return status == .failed || status == .denied
            }
            return false
        }()
        // Initialize synchronously in `init` so failed tool rows never mount collapsed and replay
        // a spurious expand animation on conversation switch or viewport re-entry.
        _isExpanded = State(initialValue: autoExpandError && initialFailed)
    }

    var effectiveAskSideQuestion: ((String) -> Void)? {
        onAskSideQuestion ?? router.onAskSideQuestion
    }

    private var isFailedOrDeniedTool: Bool {
        if case let .toolCall(_, _, status, _, _, _, _, _, _) = item {
            return status == .failed || status == .denied
        }
        return false
    }

    var detailMatchesSearchQuery: Bool {
        guard !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return OrbitStageTraceSearchHelper.itemDetailMatchesQuery(item, query: highlightQuery)
    }

    var effectiveIsExpanded: Bool {
        isExpanded || detailMatchesSearchQuery
    }

    static func == (lhs: OrbitMacStepItemRow, rhs: OrbitMacStepItemRow) -> Bool {
        lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.isActivelyThinking == rhs.isActivelyThinking
            && lhs.thoughtDurationMs == rhs.thoughtDurationMs
            && lhs.autoExpandError == rhs.autoExpandError
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.item == rhs.item
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        Group {
            switch item {
            case let .assistantThinking(_, _, text, _, _):
                thinkingRow(text: text)

            case let .assistantMessage(_, _, text, _, blocks, _):
                interimMessageRow(text: text, blocks: blocks)

            case let .toolCall(_, callId, status, summaryTitle, previewBody, detail, stepDescriptor, diffFiles, _):
                toolCallRow(
                    callId: callId,
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    stepDescriptor: stepDescriptor,
                    diffFiles: diffFiles
                )

            case let .permissionRequest(_, _, title, _, _, _, resolvedDecision, _, _, _, _):
                if let resolvedDecision {
                    resolvedPermissionRow(title: title, decision: resolvedDecision)
                }

            case let .questionRequest(_, _, questions, resolvedAnswers, _):
                if resolvedAnswers != nil {
                    HStack(spacing: 8) {
                        OrbitLucideIcon(.circleCheck, size: 14)
                            .foregroundStyle(palette.accentSky)
                            .frame(width: 16, height: 16)
                        Text(
                            questions.count == 1
                                ? OrbitL10n.fmtKey(
                                    "stage.answeredQuestion",
                                    defaultValue: "Answered %d clarifying question",
                                    questions.count
                                )
                                : OrbitL10n.fmtKey(
                                    "stage.answeredQuestions",
                                    defaultValue: "Answered %d clarifying questions",
                                    questions.count
                                )
                        )
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                    }
                    .frame(minHeight: 24)
                }

            default:
                EmptyView()
            }
        }
        .onChange(of: autoExpandError) { _, shouldOpen in
            guard shouldOpen, !userManuallyToggled, isFailedOrDeniedTool, !isExpanded else { return }
            isExpanded = true
        }
        .onChange(of: isFailedOrDeniedTool) { wasFailed, nowFailed in
            // Auto-expand immediately when a live tool transitions `.running -> .failed/.denied` mid-turn!
            guard !wasFailed, nowFailed, !userManuallyToggled, !isExpanded else { return }
            isExpanded = true
        }
    }

    func toggleRowExpansion() {
        userManuallyToggled = true
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            isExpanded = !effectiveIsExpanded
        }
    }

    @ViewBuilder
    func highlightedInlineLabel(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        color: Color
    ) -> some View {
        let integerSize = round(fontSize)
        if highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(text)
                .font(.system(size: integerSize, weight: weight, design: design))
                .foregroundStyle(color)
        } else {
            Text(
                OrbitStageTraceSearchHelper.highlightedAttributedString(
                    text,
                    fontSize: integerSize,
                    weight: weight,
                    design: design,
                    color: color,
                    highlightQuery: highlightQuery
                )
            )
        }
    }

    @ViewBuilder
    private func thinkingRow(text: String) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = OrbitMacStageLogic.resolveThinkingRowLabel(
            isActivelyThinking: isActivelyThinking,
            thoughtDurationMs: thoughtDurationMs
        )
        let open = effectiveIsExpanded && !trimmed.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !trimmed.isEmpty else { return }
                toggleRowExpansion()
            } label: {
                HStack(spacing: 8) {
                    OrbitMacPulsingLucideIcon(
                        glyph: .brain,
                        size: 14,
                        isActive: isActivelyThinking && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                    )
                    .foregroundStyle(
                        OrbitStageTraceHierarchy.stepIconForeground(
                            isHovered: isRowHovered,
                            isError: false,
                            in: palette
                        )
                    )
                    .frame(width: 16, height: 16)

                    highlightedInlineLabel(
                        label,
                        fontSize: 13,
                        weight: .regular,
                        color: OrbitStageTraceHierarchy.stepVerbForeground(
                            isHovered: isRowHovered,
                            isError: false,
                            in: palette
                        )
                    )
                    .lineLimit(1)

                    if !trimmed.isEmpty {
                        OrbitMacDisclosureChevron(
                            isExpanded: open,
                            isHovered: isRowHovered,
                            size: 10
                        )
                    }
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isRowHovered != hovering {
                    isRowHovered = hovering
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(
                isExpanded: open,
                resetIdentity: OrbitMacStageLogic.timelineItemSeq(item)
            ) {
                ZStack(alignment: .topTrailing) {
                    let thoughtFontSize = max(13, round(density.readingFontSize - 2))
                    let thoughtVersion: Int = {
                        var h = Hasher()
                        h.combine(trimmed)
                        h.combine(thoughtFontSize)
                        h.combine(highlightQuery)
                        return h.finalize()
                    }()
                    OrbitMacBoundedScrollBox(maxHeight: 210, contentVersion: thoughtVersion) {
                        Text(
                            OrbitMacStageMarkdownView.highlightedPlainAttributedString(
                                trimmed,
                                fontSize: thoughtFontSize,
                                highlightQuery: highlightQuery
                            )
                        )
                        .lineSpacing(OrbitMacStageMarkdownView.bodyLineSpacing(compact: true))
                        .foregroundStyle(OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 26)
                        .textSelection(.enabled)
                    }
                    OrbitMacStageCopyButton(text: trimmed)
                }
                .clipped()
                .padding(.leading, 24)
                .padding(.top, 6)
            }
        }
    }

    @ViewBuilder
    private func interimMessageRow(text: String, blocks: [FfiRichBlock]) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty || !blocks.isEmpty {
            let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
            let isShort = !trimmed.contains("\n") && singleLine.count <= 110
            let open = effectiveIsExpanded
            let itemSeq = OrbitMacStageLogic.timelineItemSeq(item)
            let contentVersion: UInt64? = blocks.isEmpty
                ? nil
                : OrbitMacStageMarkdownView.stableContentVersion(
                    scopeKey: "step-interim::\(router.explicitScope?.storageKey ?? cwd)",
                    seq: itemSeq,
                    text: trimmed,
                    blockCount: blocks.count
                )
            VStack(alignment: .leading, spacing: 0) {
                if isShort {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 16)
                        OrbitMacStageMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            density: density,
                            compact: true,
                            isMutedTrace: true,
                            highlightQuery: highlightQuery,
                            preferLightweightTables: blocks.count > 8,
                            contentVersion: contentVersion,
                            liveSubagents: liveSubagents,
                            subagentEntries: subagentEntries,
                            router: router
                        )
                        .equatable()
                    }
                    .frame(minHeight: 24)
                } else {
                    Button {
                        toggleRowExpansion()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(
                                    OrbitStageTraceHierarchy.stepIconForeground(
                                        isHovered: isRowHovered,
                                        isError: false,
                                        in: palette
                                    )
                                )
                                .frame(width: 16)
                            highlightedInlineLabel(
                                singleLine,
                                fontSize: 13,
                                color: OrbitStageTraceHierarchy.stepVerbForeground(
                                    isHovered: isRowHovered,
                                    isError: false,
                                    in: palette
                                )
                            )
                            .lineLimit(1)
                            OrbitMacDisclosureChevron(
                                isExpanded: open,
                                isHovered: isRowHovered,
                                size: 10
                            )
                        }
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .onHover { hovering in
                        if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                            return
                        }
                        if isRowHovered != hovering {
                            isRowHovered = hovering
                        }
                    }
                    .zIndex(1)

                    OrbitMacCollapsibleRegion(
                        isExpanded: open,
                        resetIdentity: itemSeq
                    ) {
                        OrbitMacStageMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            density: density,
                            compact: true,
                            isMutedTrace: true,
                            highlightQuery: highlightQuery,
                            preferLightweightTables: blocks.count > 8,
                            contentVersion: contentVersion,
                            liveSubagents: liveSubagents,
                            subagentEntries: subagentEntries,
                            router: router
                        )
                        .equatable()
                        .padding(.leading, 20)
                        .padding(.top, 4)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func toolCallRow(
        callId: String,
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        stepDescriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        if case let .generic(toolName, argumentsJson) = detail {
            switch OrbitStepTracePresentationCache.classifyGenericTool(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
            case let .timer(timerCall):
                timerToolCallRow(timerCall: timerCall, status: status, previewBody: previewBody)
            case let .waitAgents(waitCount):
                waitAgentsToolCallCard(
                    waitCount: waitCount,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            case .peerMessage:
                peerMessageToolCallRow(
                    toolName: toolName,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            case .standard:
                standardToolCallRow(
                    callId: callId,
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    stepDescriptor: stepDescriptor,
                    diffFiles: diffFiles
                )
            }
        } else {
            standardToolCallRow(
                callId: callId,
                status: status,
                summaryTitle: summaryTitle,
                previewBody: previewBody,
                detail: detail,
                stepDescriptor: stepDescriptor,
                diffFiles: diffFiles
            )
        }
    }

    @ViewBuilder
    private func standardToolCallRow(
        callId: String,
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        stepDescriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        let initialStep = OrbitMacStageLogic.resolveToolStep(
            status: status,
            summaryTitle: summaryTitle,
            detail: detail,
            descriptor: stepDescriptor,
            diffFiles: diffFiles,
            cwd: cwd
        )
        let detailSubagentInfo: (childId: String?, role: String)? = {
            if case let .subagent(childAgentId, role, _) = detail {
                let cleanChild = childAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (cleanChild?.isEmpty == false ? cleanChild : nil, role.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return nil
        }()
        let isSubagentStep = initialStep.kind == .subagent || detailSubagentInfo != nil
        let matchedSubagent: OrbitMacStageOverviewLogic.ResolvedSubagentMatch? = {
            guard isSubagentStep else { return nil }
            let roleCandidate = (detailSubagentInfo?.role.isEmpty == false ? detailSubagentInfo?.role : nil)
                ?? (initialStep.target.isEmpty ? nil : initialStep.target)
            return OrbitMacStageOverviewLogic.resolveSubagentMatch(
                childAgentId: detailSubagentInfo?.childId,
                callId: callId,
                roleOrTitle: roleCandidate,
                liveSubagents: liveSubagents,
                subagentEntries: subagentEntries
            )
        }()
        // Align the step row's verb/status with the live subagent's real status whenever an async
        // launcher (`invoke_subagent` / `create_agent`) returned `.completed` while the spawned
        // subagent is still running or awaiting approval.
        let effectiveToolStatus: FfiToolStatus = {
            guard isSubagentStep, let matched = matchedSubagent else { return status }
            if status == .failed || status == .denied {
                return matched.status.isActive ? .running : status
            }
            switch matched.status {
            case .running, .awaitingPermission:
                return .running
            case .failed:
                return .failed
            case .canceled:
                return .denied
            case .completed, .idle:
                return .completed
            }
        }()
        let step = effectiveToolStatus == status
            ? initialStep
            : OrbitMacStageLogic.resolveToolStep(
                status: effectiveToolStatus,
                summaryTitle: summaryTitle,
                detail: detail,
                descriptor: stepDescriptor,
                diffFiles: diffFiles,
                cwd: cwd
            )
        let isError = step.isFailed || step.isDenied
        let isImageOpenPath = step.openPath.map {
            OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: $0) == .image
        } ?? false
        let canOpenFileRead = step.kind == .fileRead && step.openPath != nil
        let canOpenFileDiff = (step.kind == .fileEdit || step.kind == .fileCreate) && step.openPath != nil
        let open = effectiveIsExpanded && step.hasExpandableDetail
        let subagentTarget: (id: String, role: String)? = {
            guard isSubagentStep else { return nil }
            let resolvedId = matchedSubagent?.openTargetId ?? detailSubagentInfo?.childId
            guard let resolvedId, !resolvedId.isEmpty else { return nil }
            let roleLabel: String = {
                if let r = detailSubagentInfo?.role, !r.isEmpty { return r }
                if let t = matchedSubagent?.title, !t.isEmpty { return t }
                return OrbitL10n.tr("Subagent")
            }()
            return (resolvedId, roleLabel)
        }()
        let subagentAvatarInfo: (seed: String, asset: OrbitSubagentAvatarAsset?, status: OrbitSubagentAvatarStatus)? = {
            guard isSubagentStep else { return nil }
            if let matched = matchedSubagent {
                let effectiveAvatarStatus: OrbitSubagentAvatarStatus = {
                    if (status == .failed || status == .denied) && !matched.status.isActive {
                        return status == .denied ? .canceled : .failed
                    }
                    return matched.status
                }()
                return (matched.seed, matched.asset, effectiveAvatarStatus)
            }
            let fallbackSeed = detailSubagentInfo?.childId ?? (step.target.isEmpty ? summaryTitle : step.target)
            let fallbackStatus: OrbitSubagentAvatarStatus = step.isRunning
                ? .running
                : (step.isDenied ? .canceled : (step.isFailed ? .failed : .completed))
            return (fallbackSeed, nil, fallbackStatus)
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    if step.hasExpandableDetail {
                        toggleRowExpansion()
                    } else if let path = step.openPath {
                        if isImageOpenPath {
                            router.onOpenFile(path)
                        } else if canOpenFileDiff {
                            router.onOpenDiff(path)
                        } else if canOpenFileRead {
                            router.onOpenFile(path)
                        }
                    } else if let subagentTarget {
                        router.onOpenSubagent(subagentTarget.id, subagentTarget.role)
                    }
                } label: {
                    HStack(spacing: 8) {
                        if let avatarInfo = subagentAvatarInfo {
                            OrbitSubagentAvatarView(
                                seed: avatarInfo.seed,
                                size: 18,
                                assetOverride: avatarInfo.asset,
                                status: avatarInfo.status,
                                showStatusBadge: !avatarInfo.status.isActive
                            )
                        } else {
                            Group {
                                if step.isRunning {
                                    OrbitMacActivitySpinner(.inline)
                                } else if isError {
                                    OrbitLucideIcon(.triangleAlert, size: 14)
                                        .foregroundStyle(palette.danger)
                                } else {
                                    OrbitLucideIcon(OrbitMacStageLogic.lucideGlyph(for: step.iconKind), size: 14)
                                        .foregroundStyle(
                                            OrbitStageTraceHierarchy.stepIconForeground(
                                                isHovered: isRowHovered,
                                                isError: false,
                                                in: palette
                                            )
                                        )
                                }
                            }
                            .frame(width: 16, height: 16)
                        }

                        Text(step.verb)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(
                                OrbitStageTraceHierarchy.stepVerbForeground(
                                    isHovered: isRowHovered,
                                    isError: isError,
                                    in: palette
                                )
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)

                        if !step.target.isEmpty {
                            highlightedInlineLabel(
                                step.target,
                                fontSize: 13,
                                design: step.kind == .subagent ? .default : .monospaced,
                                color: OrbitStageTraceHierarchy.stepTargetForeground(
                                    isHovered: isRowHovered,
                                    isError: isError,
                                    in: palette
                                )
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }

                        if let meta = step.secondaryMeta, !meta.isEmpty {
                            highlightedInlineLabel(
                                meta,
                                fontSize: 13,
                                design: .monospaced,
                                color: OrbitStageTraceHierarchy.stepMetaForeground(in: palette)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                        }

                        if step.additions > 0 || step.deletions > 0 {
                            HStack(spacing: 4) {
                                if step.additions > 0 {
                                    Text("+\(step.additions)")
                                        .foregroundStyle(palette.added)
                                }
                                if step.deletions > 0 {
                                    Text("-\(step.deletions)")
                                        .foregroundStyle(palette.removed)
                                }
                            }
                            .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
                            .fixedSize()
                            .layoutPriority(2)
                        }

                        if step.kind == .shell, !step.isRunning, let exitCode = step.exitCode, exitCode != 0 {
                            Text(OrbitL10n.fmt("exit %d", exitCode))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.danger)
                                .fixedSize()
                                .layoutPriority(2)
                        }

                        if step.hasExpandableDetail {
                            OrbitMacDisclosureChevron(
                                isExpanded: open,
                                isError: isError,
                                isHovered: isRowHovered,
                                size: 10
                            )
                            .layoutPriority(2)
                        }
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    if isRowHovered != hovering {
                        isRowHovered = hovering
                    }
                }

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: step.verb,
                                target: step.target,
                                exitCode: step.exitCode,
                                detail: detail,
                                previewBody: previewBody
                            )
                        )
                    }
                    .fixedSize()
                    .layoutPriority(2)
                }

                if let path = step.openPath, (canOpenFileRead || canOpenFileDiff) {
                    Button {
                        if isImageOpenPath {
                            router.onOpenFile(path)
                        } else if canOpenFileDiff {
                            router.onOpenDiff(path)
                        } else {
                            router.onOpenFile(path)
                        }
                    } label: {
                        Image(systemName: isImageOpenPath ? "photo" : "arrow.up.right.square")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .layoutPriority(2)
                    .help(
                        isImageOpenPath
                            ? OrbitL10n.fmt("Preview %@", OrbitPathLogic.basename(path))
                            : (canOpenFileDiff
                                ? OrbitL10n.tr("stage.openDiffReview", defaultValue: "Open in Diff Review")
                                : OrbitL10n.tr("stage.openFileInPanel", defaultValue: "Open File in Side Panel"))
                    )
                } else if let subagentTarget {
                    Button {
                        router.onOpenSubagent(subagentTarget.id, subagentTarget.role)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .layoutPriority(2)
                    .help(OrbitL10n.tr("stage.openSubagentDetails", defaultValue: "Open subagent details"))
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(
                isExpanded: open,
                resetIdentity: OrbitMacStageLogic.timelineItemSeq(item)
            ) {
                toolDetailBody(detail: detail, status: status, diffFiles: diffFiles, openPath: step.openPath)
                    .padding(.leading, 24)
                    .padding(.top, 6)
            }
        }
    }

    @ViewBuilder
    private func toolDetailBody(
        detail: FfiToolCallDetail,
        status: FfiToolStatus,
        diffFiles: [FfiDiffFile],
        openPath: String?
    ) -> some View {
        let isError = status == .failed || status == .denied
        let monoFontSize = max(12, round(density.codeFontSize))

        switch detail {
        case let .shell(command, _, _, outputPreview):
            let copyPayload = (outputPreview?.isEmpty == false ? outputPreview : nil) ?? command
            let shellVersion: Int = {
                var h = Hasher()
                h.combine(command)
                h.combine(outputPreview ?? "")
                h.combine(status)
                h.combine(showFullShellOutput)
                h.combine(monoFontSize)
                h.combine(highlightQuery)
                return h.finalize()
            }()
            ZStack(alignment: .topTrailing) {
                OrbitMacBoundedScrollBox(maxHeight: 220, contentVersion: shellVersion) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 4) {
                            Text("$")
                                .foregroundStyle(palette.fgFaint)
                            highlightedInlineLabel(
                                command,
                                fontSize: monoFontSize,
                                design: .monospaced,
                                color: OrbitStageTraceHierarchy.stepDetailCommandForeground(in: palette)
                            )
                        }
                        if let output = outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                            let forceFullForSearch = !highlightQuery.isEmpty
                                && OrbitStageTraceSearchHelper.containsQuery(output, query: highlightQuery)
                            let bounded = (showFullShellOutput || forceFullForSearch)
                                ? (text: output, wasTruncated: false)
                                : Self.boundedShellPreview(output)
                            highlightedInlineLabel(
                                bounded.text,
                                fontSize: monoFontSize,
                                design: .monospaced,
                                color: OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette)
                            )
                            if bounded.wasTruncated {
                                Button(OrbitL10n.fmt("Show full output (%d KB)", max(1, output.utf8.count / 1024))) {
                                    showFullShellOutput = true
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11, weight: .medium))
                            }
                        } else if status != .running {
                            Text(OrbitL10n.tr("stage.noOutput", defaultValue: "(no output)"))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .font(.system(size: monoFontSize, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .padding(.trailing, 26)
                    .textSelection(.enabled)
                }

                OrbitMacStageCopyButton(text: copyPayload)
                    .padding(6)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isError ? palette.danger.opacity(0.08) : palette.code)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isError ? palette.danger.opacity(0.35) : palette.hairline,
                        lineWidth: 0.5
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

        case let .fileEdit(_, unifiedDiff):
            let lines: [FfiDiffLine] = {
                if let first = diffFiles.first, !first.lines.isEmpty {
                    return first.lines
                }
                if let unifiedDiff, !unifiedDiff.isEmpty {
                    return OrbitMacStageLogic.parseUnifiedDiffFallback(unifiedDiff)
                }
                return []
            }()
            if !lines.isEmpty {
                OrbitMacInlineDiffPreview(
                    lines: lines,
                    codeFontSize: monoFontSize,
                    highlightQuery: highlightQuery,
                    onOpenDiffReview: openPath.map { path in { router.onOpenDiff(path) } }
                )
                .equatable()
            }

        case let .subagent(_, _, promptPreview):
            if !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let promptVersion: Int = {
                    var h = Hasher()
                    h.combine(promptPreview)
                    h.combine(highlightQuery)
                    return h.finalize()
                }()
                ZStack(alignment: .topTrailing) {
                    OrbitMacBoundedScrollBox(maxHeight: 160, contentVersion: promptVersion) {
                        highlightedInlineLabel(
                            promptPreview,
                            fontSize: 12,
                            color: OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .padding(.trailing, 26)
                        .textSelection(.enabled)
                    }
                    OrbitMacStageCopyButton(text: promptPreview)
                        .padding(6)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.code)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

        case let .generic(_, argumentsJson):
            let formatted = OrbitMacStageLogic.formatPrettyJSONPreview(argumentsJson)
            if !formatted.isEmpty {
                let genericVersion: Int = {
                    var h = Hasher()
                    h.combine(formatted)
                    h.combine(monoFontSize)
                    h.combine(highlightQuery)
                    return h.finalize()
                }()
                ZStack(alignment: .topTrailing) {
                    OrbitMacBoundedScrollBox(maxHeight: 180, contentVersion: genericVersion) {
                        highlightedInlineLabel(
                            formatted,
                            fontSize: monoFontSize,
                            design: .monospaced,
                            color: OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .padding(.trailing, 26)
                        .textSelection(.enabled)
                    }
                    OrbitMacStageCopyButton(text: formatted)
                        .padding(6)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.code)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

        case .fileRead, .search:
            EmptyView()
        }
    }

    private func resolvedPermissionRow(title: String, decision: String) -> some View {
        let lower = decision.lowercased()
        let denied = lower.contains("deny") || lower.contains("decline") || lower.contains("reject") || lower.contains("cancel")
        let label: String = {
            if denied { return OrbitL10n.tr("stage.permissionDenied", defaultValue: "denied") }
            if lower.contains("always") { return OrbitL10n.tr("stage.permissionAlwaysAllowed", defaultValue: "always allowed") }
            if lower == "allow" || lower == "allow_once" || lower == "accept" {
                return OrbitL10n.tr("stage.permissionAllowed", defaultValue: "allowed")
            }
            let humanized = decision.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return humanized.isEmpty ? OrbitL10n.tr("stage.resolved", defaultValue: "Resolved") : humanized
        }()
        return HStack(spacing: 6) {
            OrbitLucideIcon(denied ? .circleX : .circleCheck, size: 13)
                .foregroundStyle(denied ? palette.danger : palette.direct)
                .frame(width: 14, height: 14)
            highlightedInlineLabel(
                "\(title) · \(label)",
                fontSize: 13,
                color: denied ? palette.danger : palette.fgMuted
            )
            .lineLimit(1)
        }
        .padding(.vertical, 2)
    }
}
