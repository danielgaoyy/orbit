import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Rich Permission Approval Card (Guardian Banner, Expandable Payload, Safe Batch, Wire Tokens)

struct OrbitDecisionPermissionCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetHostId: String
    let targetAgentId: String
    let targetCwd: String
    let requestId: String
    let title: String
    let commandOrPath: String
    let detail: FfiToolCallDetail
    let allowedDecisions: [String]
    let guardianAssessment: FfiGuardianAssessment?
    let isPlanApproval: Bool
    let diffFiles: [FfiDiffFile]
    let subagent: OrbitEscalatedSubagentContext?
    let queueIndex: Int
    let queueTotal: Int
    let safeBatchCount: Int
    let isBatchSubmitting: Bool
    var shortcutState: OrbitDecisionShortcutState? = nil
    let onStepPrev: () -> Void
    let onStepNext: () -> Void
    let onApproveSafeBatch: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isDetailExpanded: Bool = false
    @State private var copiedPreview: Bool = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var submittingDecision: String?

    private struct TargetPresentation {
        let kindLabel: String
        let glyph: OrbitLucideGlyph
        let preview: String
        let secondaryMeta: String?
        let isShell: Bool
        let copyText: String?
        let openFilePath: String?
        let diffLines: [FfiDiffLine]
        let diffStats: (additions: Int, deletions: Int)?
        let expandableText: String?
        let expandLabel: String
    }

    private var effectiveRisk: OrbitPermissionRiskLevel {
        OrbitMacAppStore.resolveEffectivePermissionRisk(
            guardianAssessment: guardianAssessment,
            title: title,
            commandOrPath: commandOrPath,
            toolName: OrbitMacAppStore.extractToolName(from: detail)
        )
    }

    private var guardianRequiresHuman: Bool {
        guardianAssessment?.decision == .requireHuman
    }

    private var guardianForbidsAllow: Bool {
        guardianAssessment?.decision == .autoDeny
    }

    private var filteredOrderedDecisions: [String] {
        var source = allowedDecisions.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if source.isEmpty {
            source = guardianForbidsAllow ? ["deny"] : ["allow", "deny"]
        }
        var deduped: [String] = []
        var seen = Set<String>()
        for token in source {
            if seen.insert(token).inserted {
                deduped.append(token)
            }
        }
        let gated = deduped.filter { token in
            let isDeny = Self.isDenyToken(token)
            let isAlways = Self.isAlwaysToken(token)
            if guardianForbidsAllow && !isDeny {
                return false
            }
            if isAlways && (guardianRequiresHuman || effectiveRisk == .high || effectiveRisk == .critical || isPlanApproval) {
                return false
            }
            return true
        }
        let finalSet = gated.isEmpty ? deduped.filter(Self.isDenyToken) : gated
        return finalSet.sorted { lhs, rhs in
            Self.decisionRank(lhs) < Self.decisionRank(rhs)
        }
    }

    private var presentation: TargetPresentation {
        buildTargetPresentation()
    }

    private var headerTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return presentation.kindLabel
    }

    private var borderTint: Color {
        if guardianForbidsAllow || effectiveRisk == .critical || effectiveRisk == .high {
            return palette.danger.opacity(palette.isDark ? 0.42 : 0.32)
        }
        if guardianRequiresHuman || effectiveRisk == .medium {
            return palette.warning.opacity(palette.isDark ? 0.36 : 0.28)
        }
        return palette.hairline
    }

    var body: some View {
        let target = presentation
        let decisions = filteredOrderedDecisions
        let primaryAllow = decisions.first { !Self.isDenyToken($0) && !Self.isAlwaysToken($0) }
        let primaryAlways = decisions.first { Self.isAlwaysToken($0) }
        let primaryDeny = decisions.first { Self.isDenyToken($0) }
        let isBusy = submittingDecision != nil || isBatchSubmitting
        let monoSize = max(11, round(preferences.codeFontSize - 1))

        let _ = bindPermissionShortcuts(
            primaryAllow: primaryAllow,
            primaryAlways: primaryAlways,
            primaryDeny: primaryDeny,
            isBusy: isBusy
        )

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                if let subagent {
                    OrbitSubagentAvatarView(
                        seed: subagent.avatarSeed,
                        size: 20,
                        assetOverride: subagent.avatarAsset,
                        status: .awaitingPermission
                    )
                } else {
                    Circle()
                        .fill(
                            (effectiveRisk == .high || effectiveRisk == .critical)
                                ? palette.danger
                                : palette.warning
                        )
                        .frame(width: 7, height: 7)
                }

                OrbitLucideIcon(target.glyph, size: 14)
                    .foregroundStyle(palette.fgSecondary)

                if let subagent {
                    Text(subagent.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                }

                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let stats = target.diffStats, stats.additions > 0 || stats.deletions > 0 {
                    HStack(spacing: 4) {
                        if stats.additions > 0 {
                            Text("+\(stats.additions)")
                                .foregroundStyle(palette.added)
                        }
                        if stats.deletions > 0 {
                            Text("-\(stats.deletions)")
                                .foregroundStyle(palette.removed)
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                }

                if let subagent {
                    Button {
                        let activeInspectorHost = store.activeInspectorScope?.hostId ?? store.fleet.selectedHostId
                        let targetId = (!subagent.hostId.isEmpty && subagent.hostId != activeInspectorHost)
                            ? "\(subagent.hostId)::\(subagent.agentId)"
                            : subagent.agentId
                        store.openInspectorTab(
                            .subagent,
                            title: subagent.title.isEmpty ? OrbitL10n.tr("Subagent") : subagent.title,
                            targetId: targetId,
                            parentAgentId: subagent.parentAgentId,
                            explicitHostId: subagent.hostId.isEmpty ? nil : subagent.hostId
                        )
                    } label: {
                        HStack(spacing: 3) {
                            Text(OrbitL10n.tr("Inspect"))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Inspect child subagent"))
                }

                Text(target.kindLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                OrbitDecisionQueueStepper(
                    activeIndex: queueIndex,
                    total: queueTotal,
                    onPrev: onStepPrev,
                    onNext: onStepNext
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            OrbitMacHairline()

            // Body
            VStack(alignment: .leading, spacing: 8) {
                if let guardian = guardianAssessment {
                    guardianRiskBanner(guardian)
                } else if effectiveRisk == .high || effectiveRisk == .critical {
                    heuristicHighRiskBanner
                }

                // Target command / file / tool preview box
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if target.isShell {
                                Text("$")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Text(target.preview)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        if let meta = target.secondaryMeta, !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        if let filePath = target.openFilePath {
                            Button {
                                store.openStageLink(
                                    filePath,
                                    in: OrbitSessionScopeKey(hostId: targetHostId, agentId: targetAgentId),
                                    cwd: targetCwd
                                )
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 12))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.fgSecondary)
                            .help(OrbitL10n.tr("Open file"))
                        }
                        if let copyText = target.copyText, !copyText.isEmpty {
                            Button {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(copyText, forType: .string)
                                copiedPreview = true
                                copyResetTask?.cancel()
                                copyResetTask = Task { @MainActor in
                                    do {
                                        try await Task.sleep(nanoseconds: 1_400_000_000)
                                    } catch {
                                        return
                                    }
                                    if !Task.isCancelled {
                                        copiedPreview = false
                                    }
                                }
                            } label: {
                                OrbitLucideIcon(copiedPreview ? .check : .copy, size: 12)
                                    .frame(width: 22, height: 22)
                                    .foregroundStyle(
                                        copiedPreview ? palette.added : palette.fgSecondary
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy command or payload"))
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                // Expandable detail drawer (Shell full command, File Edit unified diff, MCP/Generic JSON)
                if !target.diffLines.isEmpty || !(target.expandableText?.isEmpty ?? true) {
                    DisclosureGroup(isExpanded: $isDetailExpanded) {
                        Group {
                            if !target.diffLines.isEmpty {
                                OrbitDecisionInlineDiffView(
                                    lines: target.diffLines,
                                    codeFontSize: monoSize
                                )
                            } else if let text = target.expandableText {
                                ScrollView([.vertical, .horizontal], showsIndicators: true) {
                                    Text(text)
                                        .font(.system(size: monoSize, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                        .padding(10)
                                }
                                .frame(maxHeight: 190)
                                .background(palette.code, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Text(isDetailExpanded ? OrbitL10n.tr("Hide details") : target.expandLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            OrbitMacHairline()

            // Footer actions: Safe Batch Approval (left) + Exact Wire Decision Buttons (right)
            // Note: Keyboard shortcuts (`⌘Y`, `⌘⇧Y`, `⌘⌫`) are routed strictly through
            // `OrbitDecisionShortcutMonitor` — NEVER SwiftUI `.keyboardShortcut(.delete, modifiers: .command)`!
            HStack(spacing: 8) {
                if safeBatchCount >= 2 {
                    Button {
                        onApproveSafeBatch()
                    } label: {
                        HStack(spacing: 5) {
                            if isBatchSubmitting {
                                OrbitMacActivitySpinner(.inline)
                            } else {
                                Image(systemName: "checkmark.circle.badge.questionmark")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            Text(OrbitL10n.fmt("Approve %d safe", safeBatchCount))
                                .monospacedDigit()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .help(OrbitL10n.tr("Approve all low/medium-risk queued tool requests (never includes plan approvals, questions, or high-risk actions)"))
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    ForEach(decisions, id: \.self) { token in
                        let isDeny = Self.isDenyToken(token)
                        let isAlways = Self.isAlwaysToken(token)
                        let isPrimaryAllow = token == primaryAllow
                        let isPrimaryAlways = token == primaryAlways
                        let isPrimaryDeny = token == primaryDeny
                        let label = Self.displayLabel(for: token)
                        let isSubmittingThis = submittingDecision == token

                        if isPrimaryAllow {
                            Button {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        OrbitMacActivitySpinner(.inline)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && !guardianRequiresHuman {
                                        OrbitDecisionShortcutBadge(keys: "⌘Y", inverted: true)
                                    }
                                }
                            }
                            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                            .orbitPointingHandCursor(!isBusy)
                            .disabled(isBusy)
                        } else if isAlways {
                            Button {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        OrbitMacActivitySpinner(.inline)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && isPrimaryAlways {
                                        OrbitDecisionShortcutBadge(keys: "⌘⇧Y")
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                        } else {
                            Button(role: isDeny ? .destructive : nil) {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        OrbitMacActivitySpinner(.inline)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && isPrimaryDeny {
                                        OrbitDecisionShortcutBadge(keys: "⌘⌫")
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderTint, lineWidth: 0.75)
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDetailExpanded)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func bindPermissionShortcuts(
        primaryAllow: String?,
        primaryAlways: String?,
        primaryDeny: String?,
        isBusy: Bool
    ) {
        guard let shortcutState else { return }
        if !isBusy, !guardianRequiresHuman, let allowToken = primaryAllow {
            shortcutState.onPermissionAllow = { submitDecision(allowToken) }
        } else {
            shortcutState.onPermissionAllow = nil
        }
        if !isBusy, let alwaysToken = primaryAlways {
            shortcutState.onPermissionAlways = { submitDecision(alwaysToken) }
        } else {
            shortcutState.onPermissionAlways = nil
        }
        if !isBusy, let denyToken = primaryDeny {
            shortcutState.onPermissionDeny = { submitDecision(denyToken) }
        } else {
            shortcutState.onPermissionDeny = nil
        }
    }

    @ViewBuilder
    private func guardianRiskBanner(_ guardian: FfiGuardianAssessment) -> some View {
        let riskTint: Color = {
            switch guardian.riskLevel {
            case .low: return palette.direct
            case .medium: return palette.warning
            case .high, .critical: return palette.danger
            }
        }()
        let riskLabel: String = {
            switch guardian.riskLevel {
            case .low: return OrbitL10n.tr("Low Risk")
            case .medium: return OrbitL10n.tr("Medium Risk")
            case .high: return OrbitL10n.tr("High Risk")
            case .critical: return OrbitL10n.tr("Critical Risk")
            }
        }()
        let tierLabel = Self.guardianTierLabel(guardian.classifierTier)
        let reasonText = guardian.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let signals = guardian.signals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(3)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                OrbitLucideIcon(guardian.riskLevel == .low ? .shieldCheck : .shieldAlert, size: 13)
                    .foregroundStyle(riskTint)

                Text(riskLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(riskTint)

                if let tierLabel {
                    Text(tierLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(riskTint.opacity(0.82))
                }

                Spacer(minLength: 4)

                if guardian.decision == .requireHuman {
                    Text(OrbitL10n.tr("Require Human"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(riskTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskTint.opacity(0.14), in: Capsule())
                } else if guardian.decision == .autoDeny {
                    Text(OrbitL10n.tr("Blocked by Guardian"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.danger)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.danger.opacity(0.14), in: Capsule())
                }
            }

            if !reasonText.isEmpty {
                Text(reasonText)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgPrimary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !signals.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(signals), id: \.self) { sig in
                        Text(Self.formatSignalLabel(sig))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(riskTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(riskTint.opacity(0.1), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(riskTint.opacity(palette.isDark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(riskTint.opacity(0.28), lineWidth: 0.5)
        )
    }

    private var heuristicHighRiskBanner: some View {
        let tint = palette.danger
        return HStack(spacing: 6) {
            OrbitLucideIcon(.shieldAlert, size: 13)
                .foregroundStyle(tint)
            Text(
                effectiveRisk == .critical
                    ? OrbitL10n.tr("Critical Risk — review command carefully before allowing")
                    : OrbitL10n.tr("High Risk — manual confirmation required")
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(palette.isDark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
        )
    }

    private func submitDecision(_ decision: String) {
        guard submittingDecision == nil else { return }
        submittingDecision = decision
        Task { @MainActor in
            if isPlanApproval {
                await store.resolvePlanApprovalWithEdits(
                    hostId: targetHostId,
                    agentId: targetAgentId,
                    requestId: requestId,
                    decision: decision,
                    editedPlanMarkdown: nil,
                    feedback: nil
                )
            } else {
                _ = await store.resolvePermissionForScope(
                    hostId: targetHostId,
                    agentId: targetAgentId,
                    requestId: requestId,
                    decision: decision
                )
            }
            submittingDecision = nil
        }
    }

    private func buildTargetPresentation() -> TargetPresentation {
        switch detail {
        case let .shell(command, cmdCwd, _, _):
            let clean = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwdHint: String? = {
                guard let cmdCwd, !cmdCwd.isEmpty else { return nil }
                let normCmd = cmdCwd.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                let normSes = targetCwd.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                guard normCmd != normSes else { return nil }
                return "cwd: \(OrbitMacStageLogic.stripWorkspacePrefix(cmdCwd, cwd: targetCwd))"
            }()
            let needsExpand = clean.contains("\n") || clean.count > 72
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Shell"),
                glyph: .terminal,
                preview: clean.isEmpty ? commandOrPath : clean,
                secondaryMeta: cwdHint,
                isShell: true,
                copyText: clean.isEmpty ? commandOrPath : clean,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: needsExpand ? clean : nil,
                expandLabel: OrbitL10n.tr("Show full command")
            )

        case let .fileEdit(path, unifiedDiff):
            let rel = OrbitMacStageLogic.stripWorkspacePrefix(path, cwd: targetCwd)
            let parsedLines: [FfiDiffLine] = {
                if let firstDiff = diffFiles.first, !firstDiff.lines.isEmpty {
                    return firstDiff.lines
                }
                if let unifiedDiff, !unifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return OrbitMacStageLogic.parseUnifiedDiffFallback(unifiedDiff)
                }
                return []
            }()
            let stats: (Int, Int)? = {
                if !diffFiles.isEmpty {
                    let add = diffFiles.reduce(0) { $0 + Int($1.additions) }
                    let del = diffFiles.reduce(0) { $0 + Int($1.deletions) }
                    return (add, del)
                }
                if !parsedLines.isEmpty {
                    let add = parsedLines.filter { $0.kind == .added }.count
                    let del = parsedLines.filter { $0.kind == .removed }.count
                    return (add, del)
                }
                return nil
            }()
            let isCreate = (unifiedDiff?.contains("--- /dev/null") ?? false)
            return TargetPresentation(
                kindLabel: isCreate ? OrbitL10n.tr("Create") : OrbitL10n.tr("Edit"),
                glyph: isCreate ? .filePlus2 : .filePenLine,
                preview: rel.isEmpty ? path : rel,
                secondaryMeta: nil,
                isShell: false,
                copyText: path,
                openFilePath: path.isEmpty ? nil : path,
                diffLines: parsedLines,
                diffStats: stats,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("View unified diff")
            )

        case let .fileRead(path, startLine, endLine):
            let rel = OrbitMacStageLogic.stripWorkspacePrefix(path, cwd: targetCwd)
            let rangeLabel: String? = {
                if let s = startLine, let e = endLine { return "L\(s)–L\(e)" }
                if let s = startLine { return "L\(s)+" }
                return nil
            }()
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Read"),
                glyph: .fileText,
                preview: rel.isEmpty ? path : rel,
                secondaryMeta: rangeLabel,
                isShell: false,
                copyText: path,
                openFilePath: path.isEmpty ? nil : path,
                diffLines: [],
                diffStats: nil,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("Show details")
            )

        case let .search(query, scope):
            let relScope = scope.map { OrbitMacStageLogic.stripWorkspacePrefix($0, cwd: targetCwd) }
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Search"),
                glyph: .search,
                preview: query.isEmpty ? commandOrPath : query,
                secondaryMeta: relScope.flatMap { $0.isEmpty ? nil : "in \($0)" },
                isShell: false,
                copyText: query,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("Show details")
            )

        case let .subagent(_, role, promptPreview):
            let cleanPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = cleanPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = firstLine.isEmpty
                ? (cleanRole.isEmpty ? OrbitL10n.tr("Subagent") : cleanRole)
                : "\(cleanRole.isEmpty ? OrbitL10n.tr("Subagent") : cleanRole) — \(firstLine)"
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Subagent"),
                glyph: .gitBranch,
                preview: preview,
                secondaryMeta: nil,
                isShell: false,
                copyText: cleanPrompt.isEmpty ? cleanRole : cleanPrompt,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: cleanPrompt.isEmpty ? nil : cleanPrompt,
                expandLabel: OrbitL10n.tr("Show prompt")
            )

        case let .generic(toolName, argumentsJson):
            let parsed = Self.parseGenericToolName(toolName)
            let trimmedArgs = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasArgs = !trimmedArgs.isEmpty && trimmedArgs != "{}" && trimmedArgs != "null"
            let pretty = hasArgs ? OrbitMacStageLogic.formatPrettyJSONPreview(trimmedArgs) : nil
            let summary = hasArgs ? Self.summarizeGenericJsonArgs(trimmedArgs) : nil
            let previewText: String = {
                if let summary, !summary.isEmpty {
                    return "\(parsed.displayLabel) · \(summary)"
                }
                return parsed.displayLabel.isEmpty ? commandOrPath : parsed.displayLabel
            }()
            return TargetPresentation(
                kindLabel: parsed.serverName ?? OrbitL10n.tr("MCP / Tool"),
                glyph: parsed.serverName != nil ? .blocks : .wrench,
                preview: previewText,
                secondaryMeta: nil,
                isShell: false,
                copyText: pretty ?? toolName,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: pretty,
                expandLabel: OrbitL10n.tr("Show arguments")
            )
        }
    }

    private static func isDenyToken(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm == "deny" || norm == "reject" || norm == "reject_once" || norm == "decline" || norm == "cancel"
    }

    private static func isAlwaysToken(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm.contains("always")
    }

    private static func decisionRank(_ raw: String) -> Int {
        if isDenyToken(raw) { return 0 }
        if isAlwaysToken(raw) { return 1 }
        return 2
    }

    private static func displayLabel(for raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "allow", "allow_once", "accept", "approve":
            return OrbitL10n.tr("Allow")
        case "allow_always", "always":
            return OrbitL10n.tr("Always Allow")
        case "deny", "reject", "reject_once":
            return OrbitL10n.tr("Deny")
        case "decline":
            return OrbitL10n.tr("Decline")
        default:
            let cleaned = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? raw : cleaned.prefix(1).uppercased() + cleaned.dropFirst()
        }
    }

    private static func guardianTierLabel(_ tier: String) -> String? {
        switch tier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "llm_tier2": return OrbitL10n.tr("LLM Review")
        case "heuristic_fallback", "ai_rubric": return OrbitL10n.tr("Heuristic")
        case "deterministic_tier1", "deterministic", "tier1": return OrbitL10n.tr("Rule Policy")
        case "fail_closed": return OrbitL10n.tr("Fail-Closed")
        default: return nil
        }
    }

    private static func formatSignalLabel(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func parseGenericToolName(_ raw: String) -> (serverName: String?, displayLabel: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("mcp__") {
            let parts = trimmed.dropFirst(5).components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 2 {
                let server = parts[0].replacingOccurrences(of: "_", with: " ").capitalized
                let action = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
                return (server, "\(server): \(action)")
            }
        }
        if let colon = trimmed.firstIndex(of: ":") {
            let server = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let action = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !server.isEmpty && !action.isEmpty {
                return (server.capitalized, "\(server): \(action)")
            }
        }
        return (nil, trimmed)
    }

    private static func summarizeGenericJsonArgs(_ rawJson: String) -> String? {
        guard let data = rawJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !obj.isEmpty else {
            return nil
        }
        let preferredKeys = ["command", "CommandLine", "path", "file", "TargetFile", "url", "query", "pattern", "repo", "title", "host_id"]
        var picked: [(String, String)] = []
        for key in preferredKeys {
            if let val = obj[key] {
                let str = stringifySummaryVal(val)
                if !str.isEmpty {
                    picked.append((key, str))
                }
                if picked.count >= 2 { break }
            }
        }
        if picked.isEmpty {
            for key in obj.keys.sorted() {
                if let val = obj[key] {
                    let str = stringifySummaryVal(val)
                    if !str.isEmpty {
                        picked.append((key, str))
                    }
                    if picked.count >= 2 { break }
                }
            }
        }
        guard !picked.isEmpty else { return nil }
        return picked.map { k, v in
            let clipped = v.count > 56 ? String(v.prefix(55)) + "…" : v
            return "\(k): \(clipped)"
        }.joined(separator: " · ")
    }

    private static func stringifySummaryVal(_ val: Any) -> String {
        if let s = val as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let b = val as? Bool { return b ? "true" : "false" }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }
}
