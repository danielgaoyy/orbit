import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Peer Agent Message Cards, Personal Agent Finish Reports & Inline Permission Checkpoints

struct OrbitMacInlineAgentMessageCard: View {
    let sourceTitle: String?
    let sourceAgentId: String?
    let sourceHostId: String?
    let text: String
    let blocks: [FfiRichBlock]
    let density: OrbitPlatformDensity
    let highlightQuery: String
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter
    var kind: FfiAgentMessageKind = .directMessage
    var event: String? = nil
    var permissionContext: FfiPermissionCheckpointRef? = nil
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false

    var body: some View {
        let cached = OrbitStepTracePresentationCache.directAgentMessage(
            text: text,
            sourceAgentId: sourceAgentId,
            sourceHostId: sourceHostId,
            sourceTitle: sourceTitle,
            event: event
        )
        let cleaned = cached.presentation
        let resolvedBody = cached.resolvedBody
        let resolvedTitle = cleaned.sourceTitle ?? sourceTitle ?? OrbitL10n.tr("Peer agent")
        let resolvedAgentId = cleaned.sourceAgentId ?? sourceAgentId
        let resolvedHostId = cleaned.sourceHostId ?? sourceHostId

        if kind == .heartbeat {
            OrbitMacWakeupRow(label: resolvedBody.isEmpty ? OrbitL10n.tr("Heartbeat") : resolvedBody)
        } else if !resolvedBody.isEmpty || !blocks.isEmpty || permissionContext != nil {
            let preview = cached.preview
            let canExpand = !resolvedBody.isEmpty || !blocks.isEmpty
            let matchesSearch = !highlightQuery.isEmpty
                && OrbitStageTraceSearchHelper.containsQuery(resolvedBody, query: highlightQuery)
            let effectiveExpanded = (isExpanded || matchesSearch) && canExpand

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Button {
                        guard canExpand else { return }
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isExpanded = !effectiveExpanded
                        }
                    } label: {
                        let matched = OrbitMacStageOverviewLogic.resolveSubagentMatch(
                            childAgentId: resolvedAgentId,
                            callId: resolvedAgentId,
                            roleOrTitle: resolvedTitle,
                            liveSubagents: liveSubagents,
                            subagentEntries: subagentEntries
                        )
                        let avatarSeed = matched?.seed ?? resolvedAgentId ?? resolvedTitle
                        let messageAvatarStatus: OrbitSubagentAvatarStatus = permissionContext != nil
                            ? .awaitingPermission
                            : (matched?.status ?? .completed)
                        HStack(spacing: 6) {
                            OrbitSubagentAvatarView(
                                seed: avatarSeed,
                                size: 18,
                                assetOverride: matched?.asset,
                                status: messageAvatarStatus,
                                showStatusBadge: !messageAvatarStatus.isActive
                            )

                            Text(resolvedTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(palette.subtleFill, in: Capsule())
                                .layoutPriority(1)

                            if let delivery = deliveryStatus, delivery == .queued || delivery == .dropped {
                                Text(delivery == .dropped ? OrbitL10n.tr("Dropped") : OrbitL10n.tr("Queued"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(
                                        delivery == .dropped ? palette.danger : palette.warning
                                    )
                                    .fixedSize()
                            }

                            if !effectiveExpanded && !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if canExpand {
                                OrbitMacDisclosureChevron(
                                    isExpanded: effectiveExpanded,
                                    isHovered: isHeaderHovered,
                                    size: 10
                                )
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                            return
                        }
                        if isHeaderHovered != hovering {
                            isHeaderHovered = hovering
                        }
                    }

                    if let onSelectSource = router.onSelectSourceSession,
                       let hostId = resolvedHostId,
                       let agentId = resolvedAgentId {
                        Button {
                            onSelectSource(hostId, agentId)
                        } label: {
                            HStack(spacing: 3) {
                                Text(OrbitL10n.tr("Jump"))
                                    .font(.system(size: 11, weight: .medium))
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.fmt("Jump to %@", resolvedTitle))
                    }
                }
                .zIndex(1)

                OrbitMacCollapsibleRegion(isExpanded: effectiveExpanded) {
                    let effectiveBlocks = cleaned.strippedEnvelope ? [] : blocks
                    OrbitMacStageMarkdownView(
                        blocks: effectiveBlocks,
                        fallbackText: resolvedBody,
                        density: density,
                        compact: true,
                        highlightQuery: highlightQuery,
                        preferLightweightTables: effectiveBlocks.count > 8,
                        contentVersion: effectiveBlocks.isEmpty
                            ? nil
                            : OrbitMacStageMarkdownView.stableContentVersion(
                                scopeKey: "agent-msg::\(resolvedHostId ?? "")::\(resolvedAgentId ?? "")",
                                seq: 0,
                                text: resolvedBody,
                                blockCount: effectiveBlocks.count
                            ),
                        subagentEntries: subagentEntries,
                        router: router
                    )
                    .equatable()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 16)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(width: 1)
                            .padding(.leading, 5)
                            .padding(.vertical, 2)
                            .allowsHitTesting(false)
                    }
                    .padding(.top, 6)
                }

                if let checkpoint = permissionContext {
                    OrbitMacInlinePermissionCheckpointBar(
                        checkpoint: checkpoint,
                        fallbackHostId: resolvedHostId,
                        onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, resolvedTitle) },
                        onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                    )
                    .padding(.top, 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

struct OrbitMacPersonalAgentFinishReportCard: View {
    let sourceTitle: String?
    let sourceAgentId: String?
    let sourceHostId: String?
    let event: String?
    let text: String
    let blocks: [FfiRichBlock]
    let timestampMs: Int64?
    let permissionContext: FfiPermissionCheckpointRef?
    let density: OrbitPlatformDensity
    let highlightQuery: String
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false

    private var statusBadge: (label: String, icon: String, color: Color) {
        let lower = (event ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("fail") || lower.contains("error") {
            return (OrbitL10n.tr("Failed"), "xmark.circle.fill", palette.danger)
        }
        if lower.contains("permission") || lower.contains("attention") {
            return (OrbitL10n.tr("Needs Approval"), "exclamationmark.circle.fill", palette.warning)
        }
        if lower.contains("cancel") || lower.contains("stop") {
            return (OrbitL10n.tr("Stopped"), "stop.circle.fill", palette.fgSecondary)
        }
        return (OrbitL10n.tr("Completed"), "checkmark.circle.fill", palette.direct)
    }

    var body: some View {
        let cached = OrbitStepTracePresentationCache.cleanFinishReport(text: text)
        let cleanBody = cached.cleanBody
        let preview = cached.preview
        let workerTitle = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (sourceTitle ?? OrbitL10n.tr("Worker"))
            : OrbitL10n.tr("Worker")
        let badge = statusBadge
        let matched = OrbitMacStageOverviewLogic.resolveSubagentMatch(
            childAgentId: sourceAgentId,
            callId: sourceAgentId,
            roleOrTitle: workerTitle,
            liveSubagents: liveSubagents,
            subagentEntries: subagentEntries
        )
        let avatarSeed = matched?.seed ?? sourceAgentId ?? workerTitle
        let fallbackReportStatus: OrbitSubagentAvatarStatus = {
            let lower = (event ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("fail") || lower.contains("error") { return .failed }
            if lower.contains("permission") || lower.contains("attention") { return .awaitingPermission }
            if lower.contains("cancel") || lower.contains("stop") { return .canceled }
            return .completed
        }()
        let reportAvatarStatus: OrbitSubagentAvatarStatus = permissionContext != nil
            ? .awaitingPermission
            : (matched?.status ?? fallbackReportStatus)
        let matchesSearch = !highlightQuery.isEmpty
            && OrbitStageTraceSearchHelper.containsQuery(cleanBody, query: highlightQuery)
        let effectiveExpanded = isExpanded || matchesSearch

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded = !effectiveExpanded
                    }
                } label: {
                    HStack(spacing: 7) {
                        OrbitSubagentAvatarView(
                            seed: avatarSeed,
                            size: 20,
                            assetOverride: matched?.asset,
                            status: reportAvatarStatus,
                            showStatusBadge: !reportAvatarStatus.isActive
                        )

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 6) {
                                Text(workerTitle)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)

                                HStack(spacing: 3) {
                                    Image(systemName: badge.icon)
                                        .font(.system(size: 10))
                                    Text(badge.label)
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .foregroundStyle(badge.color)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badge.color.opacity(0.12), in: Capsule())
                            }

                            if !effectiveExpanded && !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }

                        Spacer(minLength: 4)

                        if let ts = timestampMs, ts > 0 {
                            OrbitMacRelativeTimestampLabel(timestampMs: ts)
                        }

                        OrbitMacDisclosureChevron(
                            isExpanded: effectiveExpanded,
                            isHovered: isHeaderHovered,
                            size: 10
                        )
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    if isHeaderHovered != hovering {
                        isHeaderHovered = hovering
                    }
                }

                if let onSelectSource = router.onSelectSourceSession,
                   let hostId = sourceHostId,
                   let agentId = sourceAgentId {
                    Button {
                        onSelectSource(hostId, agentId)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.fmt("Open %@", workerTitle))
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: effectiveExpanded && !cleanBody.isEmpty) {
                VStack(alignment: .leading, spacing: 7) {
                    Rectangle()
                        .fill(palette.hairline)
                        .frame(height: 0.5)

                    OrbitMacStageMarkdownView(
                        blocks: blocks.isEmpty ? [] : blocks,
                        fallbackText: cleanBody,
                        density: density,
                        compact: true,
                        highlightQuery: highlightQuery,
                        preferLightweightTables: blocks.count > 8,
                        contentVersion: blocks.isEmpty
                            ? nil
                            : OrbitMacStageMarkdownView.stableContentVersion(
                                scopeKey: "finish-report::\(sourceHostId ?? "")::\(sourceAgentId ?? "")",
                                seq: UInt64(max(0, timestampMs ?? 0)),
                                text: cleanBody,
                                blockCount: blocks.count
                            ),
                        subagentEntries: subagentEntries,
                        router: router
                    )
                    .equatable()
                }
                .padding(.top, 7)
            }

            if let checkpoint = permissionContext {
                OrbitMacInlinePermissionCheckpointBar(
                    checkpoint: checkpoint,
                    fallbackHostId: sourceHostId,
                    onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, workerTitle) },
                    onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                )
                .padding(.top, 7)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct OrbitMacInlinePermissionCheckpointBar: View {
    let checkpoint: FfiPermissionCheckpointRef
    let fallbackHostId: String?
    let onOpenSubagent: () -> Void
    let onDecision: ((String, String, String, String) async -> Bool)?

    @Environment(\.orbitPalette) private var palette
    @State private var resolvedLocally: String? = nil
    @State private var isSubmitting: Bool = false
    @State private var failedLocally: Bool = false
    @State private var submitTask: Task<Void, Never>? = nil

    var body: some View {
        let hostId = (checkpoint.childHostId?.isEmpty == false ? checkpoint.childHostId : nil) ?? fallbackHostId ?? ""
        HStack(spacing: 8) {
            OrbitLucideIcon(.shieldCheck, size: 13)
                .foregroundStyle(palette.warning)
            Text(checkpoint.title.isEmpty ? OrbitL10n.tr("Subagent permission requested") : checkpoint.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let resolvedLocally {
                Text(resolvedLocally)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            } else if let onDecision, !hostId.isEmpty {
                let denyToken = checkpoint.allowedDecisions.first(where: {
                    let l = $0.lowercased()
                    return l == "deny" || l == "decline" || l == "reject"
                }) ?? "decline"
                let allowToken = checkpoint.allowedDecisions.first(where: {
                    let l = $0.lowercased()
                    return l == "allow" || l == "allow_once" || l == "approve"
                }) ?? "allow"

                if failedLocally && !isSubmitting {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text(OrbitL10n.tr("Failed"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(palette.danger)
                }

                if isSubmitting {
                    OrbitMacActivitySpinner(.inline)
                        .frame(width: 14, height: 14)
                }

                Button(OrbitL10n.tr("Deny")) {
                    submitDecision(
                        hostId: hostId,
                        token: denyToken,
                        resolvedLabel: OrbitL10n.tr("Denied"),
                        onDecision: onDecision
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isSubmitting)

                Button(OrbitL10n.tr("Allow")) {
                    submitDecision(
                        hostId: hostId,
                        token: allowToken,
                        resolvedLabel: OrbitL10n.tr("Allowed"),
                        onDecision: onDecision
                    )
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .orbitPointingHandCursor(!isSubmitting)
                .disabled(isSubmitting)
            } else {
                Button(OrbitL10n.tr("Inspect")) {
                    onOpenSubagent()
                }
                .buttonStyle(.link)
                .font(.system(size: 11, weight: .medium))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.28), lineWidth: 0.5)
        )
        .onChange(of: checkpoint.permissionRequestId) { _, _ in
            submitTask?.cancel()
            submitTask = nil
            resolvedLocally = nil
            isSubmitting = false
            failedLocally = false
        }
        .onDisappear {
            submitTask?.cancel()
            submitTask = nil
        }
    }

    private func submitDecision(
        hostId: String,
        token: String,
        resolvedLabel: String,
        onDecision: @escaping (String, String, String, String) async -> Bool
    ) {
        guard !isSubmitting else { return }
        let expectedRequestId = checkpoint.permissionRequestId
        let childAgentId = checkpoint.childAgentId
        isSubmitting = true
        failedLocally = false
        submitTask?.cancel()
        submitTask = Task { @MainActor in
            let ok = await onDecision(
                hostId,
                childAgentId,
                expectedRequestId,
                token
            )
            guard !Task.isCancelled, checkpoint.permissionRequestId == expectedRequestId else { return }
            isSubmitting = false
            submitTask = nil
            if ok {
                resolvedLocally = resolvedLabel
                failedLocally = false
            } else {
                failedLocally = true
            }
        }
    }
}
