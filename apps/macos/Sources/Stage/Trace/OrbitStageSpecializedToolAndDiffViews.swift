import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Specialized Step Renderers (Timer, WaitAgents, Peer Message) & Inline Unified Diff Preview

extension OrbitMacStepItemRow {
    @ViewBuilder
    func timerToolCallRow(
        timerCall: OrbitRichTimerToolCall,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let actionVerb: String = {
            if isRunning {
                switch timerCall.action {
                case .create: return OrbitL10n.tr("Scheduling timer")
                case .cancel: return OrbitL10n.tr("Canceling timer")
                case .list: return OrbitL10n.tr("stage.timerList", defaultValue: "Listed timers")
                }
            }
            let base = OrbitMacStageLogic.formatTimerToolLabel(timerCall)
            if status == .denied {
                return OrbitL10n.fmtKey("stage.toolDeclined", defaultValue: "Declined %@", base)
            }
            if status == .failed {
                return OrbitL10n.fmtKey("stage.toolFailed", defaultValue: "%@ failed", base)
            }
            return base
        }()
        let scheduleSummary: String? = {
            if let cron = timerCall.cronExpression, !cron.isEmpty {
                return cron
            }
            if let secs = timerCall.durationSeconds, secs > 0 {
                return OrbitMacStageLogic.formatCompactDuration(ms: Int64(secs * 1_000))
            }
            return timerCall.timerId
        }()
        let hasBody = (timerCall.prompt?.isEmpty == false) || (timerCall.condition?.isEmpty == false)
        let open = effectiveIsExpanded && hasBody

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if hasBody {
                        toggleRowExpansion()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Group {
                            if isRunning {
                                OrbitMacActivitySpinner(.inline)
                            } else {
                                OrbitLucideIcon(.timer, size: 14)
                                    .foregroundStyle(
                                        OrbitStageTraceHierarchy.stepIconForeground(
                                            isHovered: isRowHovered,
                                            isError: isError,
                                            in: palette
                                        )
                                    )
                            }
                        }
                        .frame(width: 16, height: 16)

                        Text(actionVerb)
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

                        if let scheduleSummary, !scheduleSummary.isEmpty {
                            Text(scheduleSummary)
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundStyle(OrbitStageTraceHierarchy.stepTargetForeground(isHovered: isRowHovered, isError: isError, in: palette))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(palette.subtleFill, in: Capsule())
                        }

                        if let condition = timerCall.condition, !condition.isEmpty {
                            Text(condition)
                                .font(.system(size: 12))
                                .foregroundStyle(OrbitStageTraceHierarchy.stepMetaForeground(in: palette))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        if hasBody {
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
                                verb: actionVerb,
                                target: scheduleSummary ?? "",
                                exitCode: nil,
                                detail: .generic(toolName: "schedule", argumentsJson: timerCall.prompt ?? ""),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: open) {
                VStack(alignment: .leading, spacing: 4) {
                    if let condition = timerCall.condition, !condition.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.circle")
                                .font(.system(size: 11))
                            Text(OrbitL10n.fmt("Condition: %@", condition))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.fgSecondary)
                    }
                    if let prompt = timerCall.prompt, !prompt.isEmpty {
                        highlightedInlineLabel(
                            prompt,
                            fontSize: 12,
                            color: OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette)
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, 24)
                .padding(.top, 6)
            }
        }
    }

    @ViewBuilder
    func waitAgentsToolCallCard(
        waitCount: Int,
        argumentsJson: String,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let agentIds = OrbitStepTracePresentationCache.stringArray(key: "agent_ids", fromJson: argumentsJson)
        let effectiveCount = max(waitCount, agentIds.count)
        let headline: String = {
            if status == .denied {
                return OrbitL10n.tr("stage.waitSubagentDeclined", defaultValue: "Cancelled subagent wait")
            }
            if status == .failed {
                return OrbitL10n.tr("stage.waitSubagentFailed", defaultValue: "Subagent wait failed")
            }
            if isRunning {
                return effectiveCount <= 1
                    ? OrbitL10n.tr("stage.waitingForSubagent", defaultValue: "Waiting for subagent")
                    : OrbitL10n.fmtKey("stage.waitingForSubagents", defaultValue: "Waiting for %d subagents", effectiveCount)
            }
            return effectiveCount <= 1
                ? OrbitL10n.tr("stage.waitedForSubagent", defaultValue: "Waited for subagent")
                : OrbitL10n.fmtKey("stage.waitedForSubagents", defaultValue: "Waited for %d subagents", effectiveCount)
        }()

        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(liveSubagents)
        let fallbackChipAvatars = OrbitSubagentAvatarRoster.assign(seeds: agentIds)
        let resolvedChips: [(id: String, seed: String, title: String, status: OrbitSubagentAvatarStatus, asset: OrbitSubagentAvatarAsset?)] = {
            if !agentIds.isEmpty {
                return agentIds.map { cid in
                    if let matched = OrbitMacStageOverviewLogic.resolveSubagentMatch(
                        childAgentId: cid,
                        callId: cid,
                        roleOrTitle: nil,
                        liveSubagents: liveSubagents,
                        subagentEntries: subagentEntries
                    ) {
                        return (matched.openTargetId ?? cid, matched.seed, matched.title, matched.status, matched.asset)
                    }
                    let short = cid.count > 14 ? String(cid.prefix(12)) + "…" : cid
                    return (cid, cid, short, isRunning ? .running : .completed, fallbackChipAvatars[cid])
                }
            }
            let active = liveSubagents.prefix(max(1, effectiveCount))
            return active.map { item in
                (item.childAgentId ?? item.providerSubagentId ?? item.id, item.avatarSeed, item.title, item.avatarStatus, avatarsById[item.id])
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Group {
                    if isRunning {
                        OrbitMacActivitySpinner(.inline)
                    } else if isError {
                        OrbitLucideIcon(.triangleAlert, size: 14)
                            .foregroundStyle(palette.danger)
                    } else {
                        OrbitLucideIcon(.circleCheck, size: 14)
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .frame(width: 16, height: 16)

                Text(headline)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isError ? palette.danger : palette.fgMuted)

                Spacer(minLength: 4)

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: headline,
                                target: agentIds.joined(separator: ", "),
                                exitCode: nil,
                                detail: .generic(toolName: "wait_agents", argumentsJson: argumentsJson),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }

            if !resolvedChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(resolvedChips, id: \.id) { chip in
                            Button {
                                router.onOpenSubagent(chip.id, chip.title)
                            } label: {
                                HStack(spacing: 5) {
                                    OrbitSubagentAvatarView(
                                        seed: chip.seed,
                                        size: 18,
                                        assetOverride: chip.asset,
                                        status: chip.status,
                                        showStatusBadge: !chip.status.isActive
                                    )
                                    Text(chip.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 7)
                                .padding(.vertical, 3)
                                .background(palette.elevated, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.fmt("Inspect %@", chip.title))
                        }
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    func peerMessageToolCallRow(
        toolName: String,
        argumentsJson: String,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let parsed = OrbitStepTracePresentationCache.peerMessageArgs(argumentsJson)
        let recipientLabel: String = {
            if let targetId = parsed.recipient,
               let match = liveSubagents.first(where: { $0.childAgentId == targetId || $0.rawEntryId == targetId }) {
                return match.title
            }
            return parsed.recipient ?? OrbitL10n.tr("peer")
        }()
        let hasMessage = !(parsed.message?.isEmpty ?? true)
        let open = effectiveIsExpanded && hasMessage

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if hasMessage {
                        toggleRowExpansion()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Group {
                            if isRunning {
                                OrbitMacActivitySpinner(.inline)
                            } else {
                                OrbitLucideIcon(.messageSquareText, size: 14)
                                    .foregroundStyle(
                                        OrbitStageTraceHierarchy.stepIconForeground(
                                            isHovered: isRowHovered,
                                            isError: isError,
                                            in: palette
                                        )
                                    )
                            }
                        }
                        .frame(width: 16, height: 16)

                        Text(isRunning ? OrbitL10n.tr("Messaging") : OrbitL10n.tr("Messaged"))
                            .font(.system(size: 13))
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

                        highlightedInlineLabel(
                            recipientLabel,
                            fontSize: 13,
                            weight: .medium,
                            color: OrbitStageTraceHierarchy.stepTargetForeground(
                                isHovered: isRowHovered,
                                isError: isError,
                                in: palette
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)

                        if !open, let msg = parsed.message, !msg.isEmpty {
                            Text(msg.replacingOccurrences(of: "\n", with: " "))
                                .font(.system(size: 13))
                                .foregroundStyle(OrbitStageTraceHierarchy.stepMetaForeground(in: palette))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        if hasMessage {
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

                if let recipientId = parsed.recipient, !recipientId.isEmpty {
                    Button {
                        router.onOpenSubagent(recipientId, recipientLabel)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.fmt("Open %@", recipientLabel))
                }

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: toolName,
                                target: recipientLabel,
                                exitCode: nil,
                                detail: .generic(toolName: toolName, argumentsJson: argumentsJson),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: open) {
                if let msg = parsed.message, !msg.isEmpty {
                    highlightedInlineLabel(
                        msg,
                        fontSize: 12,
                        color: OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette)
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .textSelection(.enabled)
                    .padding(.leading, 20)
                    .padding(.top, 5)
                }
            }
        }
    }

    static func boundedShellPreview(_ output: String) -> (text: String, wasTruncated: Bool) {
        if output.utf8.count <= maxShellPreviewBytes
            && !OrbitMacStageLogic.lineCountExceeds(output, threshold: maxShellPreviewLines) {
            return (output, false)
        }
        var linesCount = 0
        var endIdx = output.startIndex
        var bytesCount = 0
        for idx in output.indices {
            let ch = output[idx]
            bytesCount += ch.utf8.count
            if ch == "\n" {
                linesCount += 1
            }
            if bytesCount >= maxShellPreviewBytes || linesCount >= maxShellPreviewLines {
                endIdx = idx
                break
            }
            endIdx = output.index(after: idx)
        }
        return (String(output[..<endIdx]), true)
    }

    static func buildFailureBtwPrompt(
        verb: String,
        target: String,
        exitCode: Int32?,
        detail: FfiToolCallDetail,
        previewBody: String?
    ) -> String {
        var header = "\(verb) \(target)".trimmingCharacters(in: .whitespacesAndNewlines)
        if let exitCode, exitCode != 0 {
            header += " (exit \(exitCode))"
        }
        let rawBody: String = {
            switch detail {
            case let .shell(command, _, _, outputPreview):
                var pieces = ["$ \(command)"]
                if let output = outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                    pieces.append(output)
                }
                return pieces.joined(separator: "\n")
            case let .fileEdit(path, unifiedDiff):
                return unifiedDiff?.isEmpty == false ? (unifiedDiff ?? path) : path
            case let .generic(toolName, argumentsJson):
                return previewBody?.isEmpty == false ? (previewBody ?? argumentsJson) : "\(toolName): \(argumentsJson)"
            default:
                return previewBody ?? target
            }
        }()
        let clipped = rawBody.count > 900 ? String(rawBody.prefix(900)) + "\n…" : rawBody
        if clipped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return OrbitL10n.fmt("Why did this step fail and how should I fix it?\n\n%@", header)
        }
        return OrbitL10n.fmt("Why did this step fail and how should I fix it?\n\n%@\n```\n%@\n```", header, clipped)
    }
}

// MARK: - Native Inline Diff Preview (Inside Expanded File Edit Steps)

struct OrbitMacInlineDiffPreview: View, Equatable {
    let lines: [FfiDiffLine]
    let codeFontSize: CGFloat
    var highlightQuery: String = ""
    var onOpenDiffReview: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var viewportWidth: CGFloat = 0

    static func == (lhs: OrbitMacInlineDiffPreview, rhs: OrbitMacInlineDiffPreview) -> Bool {
        lhs.codeFontSize == rhs.codeFontSize
            && lhs.highlightQuery == rhs.highlightQuery
            && (lhs.onOpenDiffReview != nil) == (rhs.onOpenDiffReview != nil)
            && lhs.lines == rhs.lines
    }

    private func contentSignature(
        visibleLines: [FfiDiffLine],
        integerSize: CGFloat,
        roundedViewportWidth: Int
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(integerSize)
        hasher.combine(highlightQuery)
        hasher.combine(roundedViewportWidth)
        hasher.combine(visibleLines.count)
        for line in visibleLines {
            hasher.combine(line.kind)
            hasher.combine(line.content)
        }
        return hasher.finalize()
    }

    var body: some View {
        let integerSize = round(codeFontSize)
        let hasQuery = !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let capLines = hasQuery ? 240 : 80
        let (visibleLines, remaining): ([FfiDiffLine], Int) = {
            var collected: [FfiDiffLine] = []
            collected.reserveCapacity(min(capLines, lines.count))
            var extra = 0
            for line in lines where line.kind != .meta {
                if collected.count < capLines {
                    collected.append(line)
                } else {
                    extra += 1
                }
            }
            return (collected, extra)
        }()
        let roundedViewportWidth = Int(viewportWidth.rounded())
        let scrollContentVersion = contentSignature(
            visibleLines: visibleLines,
            integerSize: integerSize,
            roundedViewportWidth: roundedViewportWidth
        )

        VStack(alignment: .leading, spacing: 0) {
            if !visibleLines.isEmpty {
                OrbitMacBoundedScrollBox(
                    allowsHorizontalScroll: true,
                    maxHeight: 220,
                    contentVersion: scrollContentVersion
                ) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleLines.indices, id: \.self) { idx in
                            let line = visibleLines[idx]
                            let fg = foreground(for: line.kind)
                            HStack(spacing: 6) {
                                Text(prefix(for: line.kind))
                                    .foregroundStyle(fg.opacity(0.7))
                                    .frame(width: 10, alignment: .leading)
                                if hasQuery && OrbitStageTraceSearchHelper.containsQuery(line.content, query: highlightQuery) {
                                    Text(
                                        OrbitStageTraceSearchHelper.highlightedAttributedString(
                                            line.content,
                                            fontSize: integerSize,
                                            design: .monospaced,
                                            color: fg,
                                            highlightQuery: highlightQuery
                                        )
                                    )
                                    .fixedSize(horizontal: true, vertical: false)
                                } else {
                                    Text(line.content)
                                        .foregroundStyle(fg)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .font(.system(size: integerSize, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, line.kind == .hunkHeader ? 3 : 1.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                        }
                    }
                    .frame(minWidth: viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
                    .textSelection(.enabled)
                }
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear {
                                if abs(viewportWidth - geo.size.width) > 0.5 {
                                    viewportWidth = geo.size.width
                                }
                            }
                            .onChange(of: geo.size.width) { _, next in
                                if abs(viewportWidth - next) > 0.5 {
                                    viewportWidth = next
                                }
                            }
                    }
                )
            }

            if remaining > 0 || onOpenDiffReview != nil {
                if !visibleLines.isEmpty {
                    Rectangle()
                        .fill(palette.hairline)
                        .frame(height: 0.5)
                }
                HStack(spacing: 8) {
                    if remaining > 0 {
                        Text(
                            remaining == 1
                                ? OrbitL10n.fmtKey("stage.moreDiffLine", defaultValue: "… %d more diff line", remaining)
                                : OrbitL10n.fmtKey("stage.moreDiffLines", defaultValue: "… %d more diff lines", remaining)
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    if let onOpenDiffReview {
                        Button(OrbitL10n.tr("Open in Diff Review")) {
                            onOpenDiffReview()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12, weight: .medium))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minHeight: 26)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            }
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

    private func prefix(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .context, .meta: return " "
        }
    }

    private func foreground(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.fgFaint
        case .context, .meta: return palette.fgSecondary
        }
    }

    private func background(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.11)
        case .removed: return palette.removed.opacity(0.11)
        case .hunkHeader: return palette.subtleFill.opacity(0.5)
        case .context, .meta: return .clear
        }
    }
}

// MARK: - Quick Action Pill ("Ask /btw" on Failed Tool Calls)

struct OrbitMacAskBtwFailureButton: View {
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                OrbitLucideIcon(.messageCircleQuestion, size: 11)
                Text(OrbitL10n.tr("Ask /btw"))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                isHovered ? palette.activeRowFill : palette.elevated,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(OrbitL10n.tr("Ask a side question about this failure"))
    }
}
