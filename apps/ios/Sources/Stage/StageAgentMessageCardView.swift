import SwiftUI

// MARK: - Inter-Agent Peer Message / Finish Notification / Heartbeat / Child Permission Card

struct AgentMessageCardView: View {
    let selectedHostId: String?
    let actions: StageTurnActions
    let kind: FfiAgentMessageKind
    let sourceAgentId: String?
    let sourceHostId: String?
    let sourceTitle: String?
    let event: String?
    let text: String
    let permissionContext: FfiPermissionCheckpointRef?
    var isPermissionStillLive: Bool = true
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var queuedAtMs: Int64? = nil
    var dispatchedAtMs: Int64? = nil
    var settledAtMs: Int64? = nil
    let blocks: [FfiRichBlock]
    let timestampMs: Int64?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeartbeatExpanded = false
    @State private var resolvedChildDecision: String? = nil
    @State private var isSubmittingChildDecision = false
    @State private var asyncParsedBlocks: [FfiRichBlock]? = nil
    @State private var asyncParsedKey: String = ""

    private var resolvedMediaHostId: String? {
        actions.currentHostId ?? selectedHostId
    }

    private var effectiveMarkdownBlocks: [FfiRichBlock] {
        if !blocks.isEmpty { return blocks }
        let key = AgentMessageMarkdownCache.cacheKey(for: text)
        if asyncParsedKey == key, let parsed = asyncParsedBlocks {
            return parsed
        }
        if let hit = AgentMessageMarkdownCache.blocks.object(forKey: key as NSString),
           hit.rawSource == text {
            return hit.blocks
        }
        return []
    }

    private func loadAsyncMarkdownIfNeeded() async {
        guard blocks.isEmpty else { return }
        let raw = text
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let key = AgentMessageMarkdownCache.cacheKey(for: raw)
        if let hit = AgentMessageMarkdownCache.blocks.object(forKey: key as NSString),
           hit.rawSource == raw {
            if asyncParsedKey != key {
                asyncParsedKey = key
                asyncParsedBlocks = hit.blocks
            }
            return
        }
        // Dwell briefly on cache miss so cards skipped during fast scrollbar scrubbing skip detached parsing.
        do {
            try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let parsed = await Task.detached(priority: .utility) {
            parseMarkdownPreview(markdown: raw, streaming: false)
        }.value
        guard !Task.isCancelled else { return }
        AgentMessageMarkdownCache.blocks.setObject(
            ParsedMarkdownBlocksBox(rawSource: raw, blocks: parsed),
            forKey: key as NSString,
            cost: max(64, raw.utf8.count * 4)
        )
        asyncParsedKey = key
        asyncParsedBlocks = parsed
    }

    private var deliveryBadgeSpec: (label: String, color: Color)? {
        guard let visible = OrbitSubagentDisplayLogic.visibleDeliveryStatus(deliveryStatus?.logicKind) else {
            return nil
        }
        return (OrbitL10n.tr(visible.localizationKey), visible.isFailure ? palette.danger : palette.warning)
    }

    private var headerTitle: String {
        let trimmed = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = (trimmed?.isEmpty == false) ? trimmed : nil
        switch kind {
        case .heartbeat:
            return sender.map { OrbitL10n.fmt("Heartbeat · %@", $0) } ?? OrbitL10n.tr("Heartbeat Wake-up")
        case .finishNotification:
            return sender.map { OrbitL10n.fmt("%@ finished", $0) } ?? OrbitL10n.tr("Child agent finished")
        case .directMessage:
            if permissionContext != nil {
                return sender.map { OrbitL10n.fmt("Approval Needed · %@", $0) } ?? OrbitL10n.tr("Child Approval Needed")
            }
            return sender.map { OrbitL10n.fmt("Message from %@", $0) } ?? OrbitL10n.tr("Peer Message")
        }
    }

    private var accentColor: Color {
        if permissionContext != nil { return palette.warning }
        switch kind {
        case .heartbeat: return palette.fgMuted
        case .finishNotification: return palette.direct
        case .directMessage: return palette.accentViolet
        }
    }

    private var iconName: String {
        if permissionContext != nil { return "exclamationmark.shield.fill" }
        switch kind {
        case .heartbeat: return "heart.text.square"
        case .finishNotification: return "checkmark.circle.fill"
        case .directMessage: return "bubble.left.and.bubble.right.fill"
        }
    }

    private var canJumpToSource: Bool {
        guard let aid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !aid.isEmpty else {
            return false
        }
        return true
    }

    var body: some View {
        if kind == .heartbeat && permissionContext == nil {
            let hasHeartbeatBody = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard hasHeartbeatBody else { return }
                    actions.hapticLight()
                    let nextExpanded = !isHeartbeatExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isHeartbeatExpanded = nextExpanded
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(headerTitle)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if hasHeartbeatBody {
                            StepDisclosureChevron(isExpanded: isHeartbeatExpanded, opacity: 1.0)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasHeartbeatBody)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headerTitle)
                .accessibilityValue(hasHeartbeatBody ? (isHeartbeatExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed")) : "")

                if isHeartbeatExpanded && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        mediaHostId: resolvedMediaHostId,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                    .padding(.bottom, OrbitSpacing.sm)
                    .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .background(palette.subtleFill.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        } else {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 8) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let badge = deliveryBadgeSpec {
                        Text(badge.label)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(badge.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(badge.color.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if canJumpToSource,
                       let rawAid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawAid.isEmpty {
                        let resolvedSourceHostId: String = {
                            if let shid = sourceHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !shid.isEmpty {
                                return shid
                            }
                            return (actions.currentHostId ?? selectedHostId ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                        }()
                        Button {
                            actions.hapticLight()
                            if !resolvedSourceHostId.isEmpty {
                                actions.openSourceAgent(resolvedSourceHostId, rawAid)
                            } else {
                                actions.selectAgent(rawAid)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(accentColor.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Open"))
                    }
                }

                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        mediaHostId: resolvedMediaHostId,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                }

                if let perm = permissionContext {
                    OrbitHairline()
                    if let decided = resolvedChildDecision {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.direct)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.fmt("Responded: %@", OrbitFormatters.decisionLabel(decided)))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else if !isPermissionStillLive {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Resolved"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        let baseDecisions = perm.allowedDecisions.isEmpty
                            ? ["deny", "allow_always", "allow"]
                            : perm.allowedDecisions
                        let canAlways = OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
                            title: headerTitle,
                            commandOrPath: text,
                            toolName: nil,
                            argumentsJson: nil,
                            allowedDecisions: baseDecisions
                        )
                        let decisions = baseDecisions
                            .filter { canAlways || OrbitDecisionLogic.classify($0) != .allowAlways }
                            .sorted { lhs, rhs in
                                let rank: (String) -> Int = { raw in
                                    switch OrbitDecisionLogic.classify(raw) {
                                    case .decline, .cancel: return 0
                                    case .allowAlways, .allowSession: return 1
                                    case .allowOnce, .custom: return 2
                                    }
                                }
                                return rank(lhs) < rank(rhs)
                            }
                        let decisionButton: (String, Bool) -> AnyView = { dec, singleLine in
                            let kind = OrbitDecisionLogic.classify(dec)
                            let isDeny = (kind == .decline || kind == .cancel)
                            let isPrimary = (kind == .allowOnce)
                            return AnyView(
                                Button {
                                    guard !isSubmittingChildDecision else { return }
                                    OrbitHaptics.trigger(.action)
                                    isSubmittingChildDecision = true
                                    resolvedChildDecision = dec
                                    Task { @MainActor in
                                        let ok = await actions.resolveChildPermissionAsync(
                                            childHostId: perm.childHostId,
                                            childAgentId: perm.childAgentId,
                                            requestId: perm.permissionRequestId,
                                            decision: dec
                                        )
                                        isSubmittingChildDecision = false
                                        if !ok {
                                            resolvedChildDecision = nil
                                            OrbitHaptics.trigger(.warning)
                                            actions.showToast(
                                                OrbitL10n.tr("Could not send approval decision"),
                                                isWarning: true
                                            )
                                        }
                                    }
                                } label: {
                                    Text(OrbitFormatters.decisionLabel(dec))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(singleLine ? 1 : 2)
                                        .minimumScaleFactor(singleLine ? 0.9 : 1.0)
                                        .fixedSize(horizontal: singleLine, vertical: false)
                                        .foregroundStyle(
                                            isDeny ? palette.danger :
                                            isPrimary ? palette.onPrimary :
                                            palette.fgPrimary
                                        )
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                        .background(
                                            isDeny ? palette.danger.opacity(palette.isDark ? 0.16 : 0.12) :
                                            isPrimary ? palette.primary :
                                            palette.subtleFill,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isSubmittingChildDecision)
                            )
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: OrbitSpacing.sm) {
                                ForEach(decisions, id: \.self) { dec in
                                    decisionButton(dec, true)
                                }
                            }
                            VStack(spacing: OrbitSpacing.xs) {
                                ForEach(decisions.reversed(), id: \.self) { dec in
                                    decisionButton(dec, false)
                                }
                            }
                        }
                    }
                }
            }
            .padding(OrbitSpacing.md)
            .background(accentColor.opacity(palette.isDark ? 0.10 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.28), lineWidth: 0.5)
            )
        }
    }
}
