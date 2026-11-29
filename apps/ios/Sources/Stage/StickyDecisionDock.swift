import SwiftUI

struct StickyDecisionDock: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject private var stageState: OrbitStageStreamState

    @Environment(\.orbitPalette) private var palette
    @State private var focusedIndex: Int = 0
    @State private var submittingRequestIds: Set<String> = []
    @State private var transitionGuardUntil: CFTimeInterval = 0
    @State private var lastFrontRequestId: String? = nil

    init(store: OrbitIosStore) {
        self.store = store
        self._stageState = ObservedObject(wrappedValue: store.stageState)
    }

    private var pendingPermissions: [FfiTimelineItem] {
        let live = stageState.agentStage?.pendingPermissions ?? []
        return live.isEmpty ? store.demoPendingPermissions : live
    }

    private var pendingQuestions: [FfiTimelineItem] {
        let live = stageState.agentStage?.pendingQuestions ?? []
        return live.isEmpty ? store.demoPendingQuestions : live
    }

    private var combinedQueue: [FfiTimelineItem] {
        (pendingPermissions + pendingQuestions).sorted { lhs, rhs in
            itemSeq(lhs) < itemSeq(rhs)
        }
    }

    private func itemSeq(_ item: FfiTimelineItem) -> UInt64 {
        switch item {
        case let .permissionRequest(seq, _, _, _, _, _, _, _):
            return seq
        case let .questionRequest(seq, _, _, _, _):
            return seq
        default:
            return 0
        }
    }

    private var activeIndex: Int {
        guard !combinedQueue.isEmpty else { return 0 }
        return min(max(0, focusedIndex), combinedQueue.count - 1)
    }

    private var safeBatchCandidateDecisions: [OrbitGlobalPendingDecision] {
        guard let hid = store.selectedHostId, let aid = store.selectedAgentId else { return [] }
        let hostName = store.activeHost?.displayName ?? hid
        let agentTitle = store.activeAgent?.title ?? "Agent"
        return pendingPermissions.compactMap { item -> OrbitGlobalPendingDecision? in
            guard case let .permissionRequest(_, rid, title, cmdOrPath, detail, allowed, _, _) = item else { return nil }
            let (toolName, argsJson): (String?, String?) = {
                if case let .generic(tn, args) = detail { return (tn, args) }
                return (nil, nil)
            }()
            let isPlan = OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: title,
                commandOrPath: cmdOrPath,
                toolName: toolName,
                argumentsJson: argsJson
            )
            let risk = OrbitBatchApprovalLogic.assessRisk(title: title, commandOrPath: cmdOrPath, toolName: toolName)
            let decision = OrbitGlobalPendingDecision(
                id: "\(hid)::\(aid)::\(rid)",
                hostId: hid,
                hostName: hostName,
                agentId: aid,
                agentTitle: agentTitle,
                requestId: rid,
                title: title,
                commandOrPath: cmdOrPath,
                toolName: toolName,
                argumentsJson: argsJson,
                allowedDecisions: allowed,
                isPlanApproval: isPlan,
                isQuestion: false,
                riskLevel: risk
            )
            return decision.isSafeForBatchAllow ? decision : nil
        }
    }

    var body: some View {
        if !combinedQueue.isEmpty {
            let currentIdx = activeIndex
            let currentItem = combinedQueue[currentIdx]
            let totalCount = combinedQueue.count

            VStack(spacing: OrbitSpacing.xs) {
                if safeBatchCandidateDecisions.count >= 2 {
                    HStack {
                        Spacer()
                        Button {
                            store.approveLowRiskBatch(decisions: safeBatchCandidateDecisions)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.shield")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(OrbitL10n.fmt("Approve %d Low-Risk", safeBatchCandidateDecisions.count))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(palette.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                switch currentItem {
                case let .permissionRequest(_, requestId, title, commandOrPath, detail, allowedDecisions, _, _):
                    let (toolName, argsJson): (String?, String?) = {
                        if case let .generic(tn, args) = detail { return (tn, args) }
                        return (nil, nil)
                    }()
                    if let parsedPlan = OrbitPlanApprovalLogic.parsePlanApproval(
                        requestId: requestId,
                        title: title,
                        commandOrPath: commandOrPath,
                        toolName: toolName,
                        argumentsJson: argsJson
                    ) {
                        PlanReviewCardView(
                            store: store,
                            plan: parsedPlan,
                            queuePosition: currentIdx + 1,
                            totalQueued: totalCount,
                            isSubmitting: submittingRequestIds.contains(requestId),
                            onStepQueue: { delta in
                                stepQueue(by: delta, total: totalCount)
                            },
                            onResolvePlan: { action, editedMd, feedback, mode in
                                guard !submittingRequestIds.contains(requestId) else { return }
                                submittingRequestIds.insert(requestId)
                                scheduleSafetyUnlock(requestId: requestId)
                                store.resolvePlanApproval(
                                    requestId: requestId,
                                    action: action,
                                    editedPlanMarkdown: editedMd,
                                    feedback: feedback,
                                    targetMode: mode
                                )
                            }
                        )
                    } else {
                        PermissionApprovalCard(
                            store: store,
                            requestId: requestId,
                            title: title,
                            commandOrPath: commandOrPath,
                            detail: detail,
                            allowedDecisions: allowedDecisions,
                            queuePosition: currentIdx + 1,
                            totalQueued: totalCount,
                            isSubmitting: submittingRequestIds.contains(requestId)
                                || CFAbsoluteTimeGetCurrent() < transitionGuardUntil,
                            onResolve: { decision in
                                guard CFAbsoluteTimeGetCurrent() >= transitionGuardUntil else { return }
                                guard !submittingRequestIds.contains(requestId) else { return }
                                submittingRequestIds.insert(requestId)
                                scheduleSafetyUnlock(requestId: requestId)
                                store.resolvePermission(requestId: requestId, decision: decision) { _, errMsg in
                                    submittingRequestIds.remove(requestId)
                                    if let errMsg, !errMsg.isEmpty {
                                        store.showToast(OrbitErrorFormatter.humanize(errMsg))
                                    }
                                }
                            },
                            onStepQueue: { delta in
                                stepQueue(by: delta, total: totalCount)
                            }
                        )
                    }

                case let .questionRequest(_, requestId, questions, _, _):
                    QuestionDecisionCard(
                        store: store,
                        requestId: requestId,
                        questions: questions,
                        queuePosition: currentIdx + 1,
                        totalQueued: totalCount,
                        onDidSubmit: {
                            transitionGuardUntil = CFAbsoluteTimeGetCurrent() + 0.35
                        },
                        onStepQueue: { delta in
                            stepQueue(by: delta, total: totalCount)
                        }
                    )

                default:
                    EmptyView()
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.top, OrbitSpacing.sm)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onChange(of: combinedQueue.count) { newCount in
                if focusedIndex >= newCount {
                    focusedIndex = max(0, newCount - 1)
                }
                let activeIds = Set(combinedQueue.compactMap { item -> String? in
                    switch item {
                    case let .permissionRequest(_, rid, _, _, _, _, _, _),
                         let .questionRequest(_, rid, _, _, _):
                        return rid
                    default:
                        return nil
                    }
                })
                submittingRequestIds = submittingRequestIds.intersection(activeIds)
            }
        }
    }

    private func scheduleSafetyUnlock(requestId: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            submittingRequestIds.remove(requestId)
        }
    }

    private func stepQueue(by delta: Int, total: Int) {
        guard total > 1 else { return }
        store.hapticLight()
        withAnimation(.easeInOut(duration: 0.18)) {
            focusedIndex = (activeIndex + delta + total) % total
        }
    }
}

// MARK: - Queue Stepper Pill (`< 1 of N >`)

private struct DecisionQueueStepperPill: View {
    let position: Int
    let total: Int
    let accent: Color
    let onStep: (Int) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(accent)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous Pending Decision")

            Text("\(position) of \(total)")
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(accent)

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(accent)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next Pending Decision")
        }
        .frame(height: 28)
        .background(accent.opacity(0.12))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(accent.opacity(0.28), lineWidth: 0.5)
        )
    }
}

// MARK: - 1-Tap Permission Approval Card

private struct PermissionApprovalCard: View {
    @ObservedObject var store: OrbitIosStore
    let requestId: String
    let title: String
    let commandOrPath: String
    let detail: FfiToolCallDetail
    let allowedDecisions: [String]
    let queuePosition: Int
    let totalQueued: Int
    let isSubmitting: Bool
    let onResolve: (String) -> Void
    let onStepQueue: (Int) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var showDetails: Bool = false

    private var decisions: [String] {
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

    private var inspectPayload: OrbitInspectableDecisionPayload {
        switch detail {
        case let .shell(command, cwd, exitCode, outputPreview):
            var meta: [String] = []
            if let cwd, !cwd.isEmpty { meta.append("cwd: \(cwd)") }
            if let exitCode { meta.append("exit: \(exitCode)") }
            let body = [meta.joined(separator: "  ·  "), outputPreview ?? ""]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
            return OrbitDecisionLogic.inspectablePayload(
                rawArgsJson: nil,
                command: command,
                diff: body.isEmpty ? nil : body,
                path: cwd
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

    private var targetPreview: String {
        switch detail {
        case let .shell(command, _, _, _):
            return "$ \(command)"
        case let .fileEdit(path, _), let .fileRead(path, _, _):
            return path
        default:
            return commandOrPath
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)

                Text(title.isEmpty ? "Approval Required" : title)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if inspectPayload.hasInspectableContent {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showDetails ? "Hide Details" : "Inspect")
                                .font(OrbitTypography.meta(.medium))
                            Image(systemName: showDetails ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(palette.fgSecondary)
                    }
                    .buttonStyle(.plain)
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

            if !targetPreview.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(targetPreview)
                        .orbitCodeStyle()
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(showDetails ? nil : 3)
                        .padding(.horizontal, OrbitSpacing.sm + 2)
                        .padding(.vertical, OrbitSpacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.code)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }

            if showDetails {
                inspectDetailBox
            }

            HStack(spacing: OrbitSpacing.sm) {
                ForEach(decisions, id: \.self) { dec in
                    decisionButton(dec)
                }
            }
            .disabled(isSubmitting)
            .opacity(isSubmitting ? 0.65 : 1.0)
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.4), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.08), radius: 10, y: 2)
    }

    @ViewBuilder
    private var inspectDetailBox: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 6) {
                if !targetPreview.isEmpty {
                    Text(targetPreview)
                        .font(OrbitTypography.code(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let path = inspectPayload.path, !path.isEmpty {
                    Text("Path: \(path)")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let diff = inspectPayload.diff, !diff.isEmpty {
                    Text(diff)
                        .orbitCodeStyle()
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let json = inspectPayload.formattedArgsJson, !json.isEmpty {
                    Text(json)
                        .orbitCodeStyle()
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(OrbitSpacing.sm)
        }
        .frame(maxHeight: 160)
        .background(palette.code)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func decisionButton(_ decision: String) -> some View {
        let kind = OrbitDecisionLogic.classify(decision)
        let isDeny = (kind == .decline || kind == .cancel)
        let isAlways = (kind == .allowAlways || kind == .allowSession)
        let isPrimaryAllow = (kind == .allowOnce)

        return Button {
            onResolve(decision)
        } label: {
            Text(OrbitDecisionLogic.decisionLabel(decision))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(
                    isDeny ? palette.danger :
                    isPrimaryAllow ? palette.onPrimary :
                    palette.fgPrimary
                )
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .background(
                    isDeny ? palette.danger.opacity(0.12) :
                    isPrimaryAllow ? palette.primary :
                    palette.subtleFill
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isDeny ? palette.danger.opacity(0.3) :
                            (isAlways || kind == .custom) ? palette.hairline :
                            Color.clear,
                            lineWidth: 0.5
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Single / Multi-Select & Custom Answer Question Card (Unclipped Natural Height)

private struct QuestionDecisionCard: View {
    @ObservedObject var store: OrbitIosStore
    let requestId: String
    let questions: [FfiQuestionItem]
    let queuePosition: Int
    let totalQueued: Int
    let onDidSubmit: () -> Void
    let onStepQueue: (Int) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var selectedByQuestion: [String: Set<String>] = [:]
    @State private var customInputByQuestion: [String: String] = [:]

    private var totalOptionCount: Int {
        questions.reduce(0) { $0 + $1.options.count }
    }

    private var requiresScrolling: Bool {
        questions.count > 1 || totalOptionCount > 6
    }

    private var canSubmit: Bool {
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { q in
            let selected = selectedByQuestion[q.id] ?? []
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !selected.isEmpty || !custom.isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.primary)

                Text("Input Requested")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)

                Spacer(minLength: OrbitSpacing.xs)

                if totalQueued > 1 {
                    DecisionQueueStepperPill(
                        position: queuePosition,
                        total: totalQueued,
                        accent: palette.primary,
                        onStep: onStepQueue
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.md)

            if requiresScrolling {
                ScrollView(.vertical, showsIndicators: true) {
                    questionsListContent
                }
                .frame(maxHeight: 320)
            } else {
                questionsListContent
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                submitAnswers()
            } label: {
                Text("Submit Answer")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(canSubmit ? palette.onPrimary : palette.fgMuted)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(canSubmit ? palette.primary : palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .padding(.horizontal, OrbitSpacing.md)
        }
        .padding(.vertical, OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(palette.primary.opacity(0.35), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.08), radius: 10, y: 2)
        .onChange(of: requestId) { _ in
            selectedByQuestion = [:]
            customInputByQuestion = [:]
        }
    }

    private var questionsListContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            ForEach(questions, id: \.id) { q in
                questionBlock(q)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
    }

    private func questionBlock(_ q: FfiQuestionItem) -> some View {
        let selected = selectedByQuestion[q.id] ?? []

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            if let header = q.header, !header.isEmpty {
                Text(header.uppercased())
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
            }

            Text(q.question)
                .orbitBodyStyle(.medium)
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if q.isMultiSelect {
                Text("Select all that apply")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }

            if !q.options.isEmpty {
                VStack(spacing: OrbitSpacing.xs) {
                    ForEach(q.options, id: \.self) { option in
                        let isChosen = selected.contains(option)
                        Button {
                            toggleOption(question: q, option: option)
                        } label: {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(
                                    systemName: q.isMultiSelect
                                        ? (isChosen ? "checkmark.square.fill" : "square")
                                        : (isChosen ? "largecircle.fill.circle" : "circle")
                                )
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(isChosen ? palette.primary : palette.fgMuted)

                                Text(option)
                                    .font(OrbitTypography.subhead(isChosen ? .medium : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, OrbitSpacing.sm)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .background(isChosen ? palette.activeRowFill : palette.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isChosen ? palette.primary.opacity(0.5) : palette.hairline, lineWidth: 0.5)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "pencil")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)

                TextField(
                    "Custom answer…",
                    text: Binding(
                        get: { customInputByQuestion[q.id] ?? "" },
                        set: { val in
                            customInputByQuestion[q.id] = val
                            if !q.isMultiSelect && !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                selectedByQuestion[q.id] = []
                            }
                        }
                    )
                )
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    private func toggleOption(question: FfiQuestionItem, option: String) {
        store.hapticLight()
        var current = selectedByQuestion[question.id] ?? []
        if question.isMultiSelect {
            if current.contains(option) {
                current.remove(option)
            } else {
                current.insert(option)
            }
        } else {
            if current.contains(option) {
                current.removeAll()
            } else {
                current = [option]
                customInputByQuestion[question.id] = ""
            }
        }
        selectedByQuestion[question.id] = current
    }

    private func submitAnswers() {
        let payload: [[String]] = questions.map { q in
            var list = Array(selectedByQuestion[q.id] ?? [])
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                list.append(custom)
            }
            return list
        }
        onDidSubmit()
        store.answerQuestion(requestId: requestId, answers: payload)
    }
}
