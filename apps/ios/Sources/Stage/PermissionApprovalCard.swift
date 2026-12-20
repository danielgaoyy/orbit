import SwiftUI

func localizedDecisionLabel(_ raw: String) -> String {
    let base = OrbitDecisionLogic.decisionLabel(raw)
    switch base {
    case "Approve", "Accept", "Allow", "Allow Once", "Allow for Session",
         "Always Allow", "Deny", "Reject", "Decline", "Cancel", "Submit":
        return OrbitL10n.tr(base)
    default:
        return base
    }
}

// MARK: - 1-Tap Permission Approval Card

struct PermissionApprovalCard: View {
    let requestId: String
    let title: String
    let commandOrPath: String
    let detail: FfiToolCallDetail
    let allowedDecisions: [String]
    let queuePosition: Int
    let totalQueued: Int
    let isSubmitting: Bool
    let viewportBudget: CGFloat
    let onResolve: (String) -> Void
    let onStepQueue: (Int) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDetails: Bool = false
    @State private var cachedInspectPayload: (detail: FfiToolCallDetail, payload: OrbitInspectableDecisionPayload)? = nil

    /// `store` is accepted (and ignored) solely for source compatibility with callers;
    /// omitting `@ObservedObject` prevents unrelated store ticks from re-rendering the card.
    init(
        store: OrbitIosStore? = nil,
        requestId: String,
        title: String,
        commandOrPath: String,
        detail: FfiToolCallDetail,
        allowedDecisions: [String],
        queuePosition: Int,
        totalQueued: Int,
        isSubmitting: Bool,
        viewportBudget: CGFloat = 0,
        onResolve: @escaping (String) -> Void,
        onStepQueue: @escaping (Int) -> Void
    ) {
        _ = store
        self.requestId = requestId
        self.title = title
        self.commandOrPath = commandOrPath
        self.detail = detail
        self.allowedDecisions = allowedDecisions
        self.queuePosition = queuePosition
        self.totalQueued = totalQueued
        self.isSubmitting = isSubmitting
        self.viewportBudget = viewportBudget
        self.onResolve = onResolve
        self.onStepQueue = onStepQueue
    }

    private var inspectDetailMaxHeight: CGFloat {
        guard viewportBudget > 0 else { return 160 }
        return min(160, max(56, viewportBudget - 210))
    }

    private func computeTargetPreview() -> String {
        switch detail {
        case let .shell(command, _, _, _):
            return "$ \(command)"
        case let .fileEdit(path, _), let .fileRead(path, _, _):
            return path
        default:
            return commandOrPath
        }
    }

    private func computeDecisions(targetPreview: String) -> [String] {
        let base = allowedDecisions.isEmpty ? ["deny", "allow_always", "allow"] : allowedDecisions
        let (toolName, argsJson): (String?, String?) = {
            if case let .generic(tn, args) = detail { return (tn, args) }
            return (nil, nil)
        }()
        let canAlwaysAllow = OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
            title: title,
            commandOrPath: commandOrPath.isEmpty ? targetPreview : commandOrPath,
            toolName: toolName,
            argumentsJson: argsJson,
            allowedDecisions: base
        )
        let filtered = base.filter { canAlwaysAllow || OrbitDecisionLogic.classify($0) != .allowAlways }
        // Unify button order across Live & Demo modes: Deny | Always Allow | Allow
        return filtered.sorted { lhs, rhs in
            decisionOrderRank(lhs) < decisionOrderRank(rhs)
        }
    }

    private func decisionOrderRank(_ raw: String) -> Int {
        switch OrbitDecisionLogic.classify(raw) {
        case .decline, .cancel: return 0
        case .allowAlways, .allowSession: return 1
        case .allowOnce, .custom: return 2
        }
    }

    /// Cheap O(n) check without invoking `JSONSerialization` while details remain collapsed.
    /// Avoids surfacing a no-op `Inspect` button for short single-line commands or paths with no extra detail.
    private func canInspectDetail(targetPreview: String) -> Bool {
        let isLongTarget = targetPreview.contains("\n") || targetPreview.count > 90
        switch detail {
        case let .shell(_, cwd, exitCode, outputPreview):
            return isLongTarget
                || !(cwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || exitCode != nil
                || !(outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        case let .fileEdit(_, unifiedDiff):
            return isLongTarget
                || !(unifiedDiff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        case .fileRead:
            return isLongTarget
        case let .generic(_, argumentsJson):
            let compact = argumentsJson.filter { !$0.isWhitespace }
            return isLongTarget || (!compact.isEmpty && compact != "{}" && compact != "[]")
        case let .search(query, scope):
            let trimmedTarget = targetPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasExtraQuery = !trimmedQuery.isEmpty && trimmedQuery != trimmedTarget
            let hasExtraScope = !(scope?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                && scope?.trimmingCharacters(in: .whitespacesAndNewlines) != trimmedTarget
            return isLongTarget || hasExtraQuery || hasExtraScope
        case let .subagent(_, _, promptPreview):
            let trimmedTarget = targetPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            return isLongTarget || (!trimmedPrompt.isEmpty && trimmedPrompt != trimmedTarget)
        }
    }

    private static func buildInspectPayload(for detail: FfiToolCallDetail) -> OrbitInspectableDecisionPayload {
        switch detail {
        case let .shell(command, cwd, exitCode, outputPreview):
            var meta: [String] = []
            if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                meta.append(OrbitL10n.fmt("cwd: %@", cwd))
            }
            if let exitCode {
                meta.append(OrbitL10n.fmt("exit: %d", exitCode))
            }
            let body = [meta.joined(separator: "  ·  "), outputPreview ?? ""]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
            return OrbitDecisionLogic.inspectablePayload(
                rawArgsJson: nil,
                command: command,
                diff: body.isEmpty ? nil : body,
                path: nil
            )
        case let .fileEdit(path, unifiedDiff):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: nil, diff: unifiedDiff, path: path)
        case let .fileRead(path, _, _):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: nil, diff: nil, path: path)
        case let .generic(_, argumentsJson):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: argumentsJson, command: nil, diff: nil, path: nil)
        case let .search(query, scope):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: query, diff: nil, path: scope)
        case let .subagent(_, _, promptPreview):
            return OrbitDecisionLogic.inspectablePayload(rawArgsJson: nil, command: promptPreview, diff: nil, path: nil)
        }
    }

    var body: some View {
        let resolvedTarget = computeTargetPreview()
        let resolvedDecisions = computeDecisions(targetPreview: resolvedTarget)
        let resolvedTitle = title.isEmpty ? OrbitL10n.tr("Approval Required") : title

        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .center, spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                Text(resolvedTitle)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if showDetails || canInspectDetail(targetPreview: resolvedTarget) {
                    Button {
                        OrbitHaptics.trigger(.light)
                        let nextShow = !showDetails
                        if nextShow, cachedInspectPayload?.detail != detail {
                            cachedInspectPayload = (detail, Self.buildInspectPayload(for: detail))
                        }
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            showDetails = nextShow
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showDetails ? OrbitL10n.tr("Hide Details") : OrbitL10n.tr("Inspect"))
                                .font(OrbitTypography.meta(.medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(showDetails ? 180 : 0))
                                .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: showDetails)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitDockPressableButtonStyle())
                    .accessibilityLabel(showDetails ? OrbitL10n.tr("Hide Details") : OrbitL10n.tr("Inspect"))
                }

                if totalQueued > 1 {
                    DecisionQueueStepperPill(
                        position: queuePosition,
                        total: totalQueued,
                        accent: palette.warning,
                        onStep: onStepQueue
                    )
                }
            }

            if !resolvedTarget.isEmpty {
                OrbitDockHorizontalScrollView {
                    Text(resolvedTarget)
                        .orbitCodeStyle()
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .lineLimit(showDetails ? nil : 3)
                        .padding(.horizontal, OrbitSpacing.sm + 2)
                        .padding(.vertical, OrbitSpacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.code)
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }

            if showDetails {
                let payload = cachedInspectPayload?.detail == detail
                    ? cachedInspectPayload?.payload ?? Self.buildInspectPayload(for: detail)
                    : Self.buildInspectPayload(for: detail)
                inspectDetailBox(payload: payload, displayedTarget: resolvedTarget)
                    .transition(.orbitDisclosure(reduceMotion: reduceMotion, fadeWhenReduced: true))
            }

            decisionButtonsLayout(resolvedDecisions)
                .disabled(isSubmitting)
                .opacity(isSubmitting ? 0.65 : 1.0)
        }
        .padding(OrbitDockMetrics.cardPadding)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.cardOuterRadius, style: .continuous)
                .strokeBorder(
                    palette.borderDefault,
                    lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                )
        )
        .shadow(
            color: OrbitDockMetrics.cardShadowColor(palette: palette),
            radius: OrbitDockMetrics.cardShadowRadius,
            y: OrbitDockMetrics.cardShadowY
        )
        .onChange(of: requestId) {
            showDetails = false
            cachedInspectPayload = nil
        }
        .onChange(of: detail) { _, newDetail in
            if showDetails {
                cachedInspectPayload = (newDetail, Self.buildInspectPayload(for: newDetail))
            } else {
                cachedInspectPayload = nil
            }
        }
    }

    @ViewBuilder
    private func inspectDetailBox(
        payload: OrbitInspectableDecisionPayload,
        displayedTarget: String
    ) -> some View {
        let trimmedTarget = displayedTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraCommand: String? = {
            guard let cmd = payload.command, !cmd.isEmpty else { return nil }
            if cmd == trimmedTarget || "$ \(cmd)" == trimmedTarget { return nil }
            return cmd
        }()
        let extraPath: String? = {
            guard let path = payload.path, !path.isEmpty else { return nil }
            if path == trimmedTarget { return nil }
            return path
        }()
        let extraDiff = (payload.diff?.isEmpty == false) ? payload.diff : nil
        let extraJson = (payload.formattedArgsJson?.isEmpty == false) ? payload.formattedArgsJson : nil
        let hasExtraContent = extraCommand != nil || extraPath != nil || extraDiff != nil || extraJson != nil

        if hasExtraContent {
            let maxDetailH = inspectDetailMaxHeight
            OrbitBoundedDockScroll(maxHeight: maxDetailH, estimatedHeight: min(maxDetailH, 72)) {
                VStack(alignment: .leading, spacing: 6) {
                    if let extraCommand {
                        Text(extraCommand)
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraPath {
                        Text(OrbitL10n.fmt("Path: %@", extraPath))
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraDiff {
                        Text(extraDiff)
                            .orbitCodeStyle()
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let extraJson {
                        Text(extraJson)
                            .orbitCodeStyle()
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(OrbitSpacing.sm + 2)
            }
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    @ViewBuilder
    private func decisionButtonsLayout(_ decisions: [String]) -> some View {
        let primaryDecisions = decisions.filter { OrbitDecisionLogic.classify($0) == .allowOnce }
        let secondaryDecisions = decisions.filter { OrbitDecisionLogic.classify($0) != .allowOnce }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: OrbitSpacing.sm) {
                ForEach(decisions, id: \.self) { dec in
                    decisionButton(dec, singleLine: true)
                }
            }

            if !primaryDecisions.isEmpty && !secondaryDecisions.isEmpty {
                VStack(spacing: OrbitSpacing.sm) {
                    if secondaryDecisions.count <= 2 {
                        HStack(spacing: OrbitSpacing.sm) {
                            ForEach(secondaryDecisions, id: \.self) { dec in
                                decisionButton(dec, singleLine: false)
                            }
                        }
                    } else {
                        ForEach(secondaryDecisions, id: \.self) { dec in
                            decisionButton(dec, singleLine: false)
                        }
                    }
                    ForEach(primaryDecisions, id: \.self) { dec in
                        decisionButton(dec, singleLine: false)
                    }
                }
            } else {
                VStack(spacing: OrbitSpacing.sm) {
                    ForEach(decisions, id: \.self) { dec in
                        decisionButton(dec, singleLine: false)
                    }
                }
            }
        }
    }

    private func decisionButton(_ decision: String, singleLine: Bool) -> some View {
        let kind = OrbitDecisionLogic.classify(decision)
        let isDeny = (kind == .decline || kind == .cancel)
        let isAlways = (kind == .allowAlways || kind == .allowSession)
        let isPrimaryAllow = (kind == .allowOnce)
        let label = localizedDecisionLabel(decision)

        return Button {
            onResolve(decision)
        } label: {
            Text(label)
                .font(OrbitTypography.subhead(isPrimaryAllow ? .semibold : .medium))
                .foregroundStyle(
                    isDeny ? palette.danger :
                    isPrimaryAllow ? palette.onPrimary :
                    palette.fgPrimary
                )
                .lineLimit(singleLine ? 1 : 2)
                .fixedSize(horizontal: singleLine, vertical: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .background(
                    isDeny ? palette.danger.opacity(palette.isDark ? 0.16 : 0.10) :
                    isPrimaryAllow ? palette.primary :
                    palette.subtleFill
                )
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(
                            isDeny ? palette.danger.opacity(0.28) :
                            (isAlways || kind == .custom) ? palette.borderDefault :
                            Color.clear,
                            lineWidth: 0.5
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
        .accessibilityLabel(label)
    }
}
