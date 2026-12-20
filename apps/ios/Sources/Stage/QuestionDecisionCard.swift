import SwiftUI

// MARK: - Single / Multi-Select & Custom Answer Question Card

struct QuestionDecisionCard: View {
    let store: OrbitIosStore
    var hostId: String? = nil
    var agentId: String? = nil
    let requestId: String
    let questions: [FfiQuestionItem]
    let viewportBudget: CGFloat
    let queuePosition: Int
    let totalQueued: Int
    let onDidSubmit: () -> Void
    let onStepQueue: (Int) -> Void
    var onSubmitAnswers: (([[String]], @escaping @MainActor (Bool) -> Void) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @FocusState private var focusedQuestionId: String?
    @State private var selectedByQuestion: [String: Set<String>] = [:]
    @State private var customInputByQuestion: [String: String] = [:]
    @State private var isSubmittingAnswer: Bool = false
    @State private var submitUnlockTask: Task<Void, Never>? = nil

    private static let leadingIconSlotSize: CGFloat = 18
    private static let submitUnlockNanoseconds: UInt64 = 3_500_000_000

    private var questionsMaxHeight: CGFloat {
        // Reserve vertical room for the anchored header row, submit CTA, and card padding/spacing.
        // Allow shrinking below 84pt on cramped viewports (e.g. keyboard open) so Submit Answer stays pinned.
        let chromeReserve: CGFloat = OrbitSpacing.hitTarget + OrbitSpacing.hitTarget + OrbitSpacing.md * 4
        guard viewportBudget > 0 else { return 180 }
        return max(44, viewportBudget - chromeReserve)
    }

    private var canSubmit: Bool {
        guard !isSubmittingAnswer, !questions.isEmpty else { return false }
        return questions.allSatisfy { q in
            let selected = selectedByQuestion[q.id] ?? []
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !selected.isEmpty || !custom.isEmpty
        }
    }

    var body: some View {
        let submitEnabled = canSubmit

        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            HStack(alignment: .center, spacing: OrbitSpacing.xs) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.primary)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Input Requested"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if totalQueued > 1 {
                    DecisionQueueStepperPill(
                        position: queuePosition,
                        total: totalQueued,
                        accent: palette.primary,
                        onStep: { delta in
                            focusedQuestionId = nil
                            onStepQueue(delta)
                        }
                    )
                }
            }
            .frame(minHeight: OrbitSpacing.hitTarget)
            .padding(.horizontal, OrbitDockMetrics.cardPadding)

            OrbitBoundedDockScroll(
                maxHeight: questionsMaxHeight,
                estimatedHeight: min(questionsMaxHeight, CGFloat(max(1, questions.count)) * 96)
            ) {
                questionsListContent
            }

            Button {
                submitAnswers()
            } label: {
                Text(OrbitL10n.tr("Submit Answer"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(submitEnabled ? palette.onPrimary : palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, OrbitSpacing.sm)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(submitEnabled ? palette.primary : palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                            .strokeBorder(submitEnabled ? Color.clear : palette.hairline, lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitDockPressableButtonStyle())
            .disabled(!submitEnabled)
            .opacity(isSubmittingAnswer ? 0.65 : 1.0)
            .padding(.horizontal, OrbitDockMetrics.cardPadding)
        }
        .padding(.vertical, OrbitDockMetrics.cardPadding)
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
            focusedQuestionId = nil
            selectedByQuestion = [:]
            customInputByQuestion = [:]
            clearSubmitState()
        }
        .onDisappear {
            focusedQuestionId = nil
            clearSubmitState()
        }
    }

    private var questionsListContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            ForEach(Array(questions.enumerated()), id: \.element.id) { index, q in
                let nextQuestionId = (index + 1 < questions.count) ? questions[index + 1].id : nil
                questionBlock(q, nextQuestionId: nextQuestionId)
            }
        }
        .padding(.horizontal, OrbitDockMetrics.cardPadding)
    }

    private func questionBlock(_ q: FfiQuestionItem, nextQuestionId: String?) -> some View {
        let selected = selectedByQuestion[q.id] ?? []
        let isFieldFocused = focusedQuestionId == q.id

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
                Text(OrbitL10n.tr("Select all that apply"))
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
                            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                Image(
                                    systemName: q.isMultiSelect
                                        ? (isChosen ? "checkmark.square.fill" : "square")
                                        : (isChosen ? "largecircle.fill.circle" : "circle")
                                )
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(isChosen ? palette.primary : palette.fgMuted)
                                .frame(width: Self.leadingIconSlotSize, height: Self.leadingIconSlotSize)
                                .accessibilityHidden(true)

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
                            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                                    .strokeBorder(
                                        isChosen ? palette.borderStrong : palette.hairline,
                                        lineWidth: isChosen ? 1 : 0.5
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.985, pressedOpacity: 0.85))
                        .accessibilityLabel(option)
                        .accessibilityAddTraits(isChosen ? .isSelected : [])
                    }
                }
            }

            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "pencil")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(isFieldFocused ? palette.primary : palette.fgMuted)
                    .frame(width: Self.leadingIconSlotSize, height: Self.leadingIconSlotSize)
                    .accessibilityHidden(true)

                TextField(
                    OrbitL10n.tr("Custom answer…"),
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
                .focused($focusedQuestionId, equals: q.id)
                .submitLabel(nextQuestionId == nil ? .done : .next)
                .onSubmit {
                    focusedQuestionId = nextQuestionId
                }
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                    .strokeBorder(
                        isFieldFocused ? palette.borderStrong : palette.hairline,
                        lineWidth: isFieldFocused ? 1 : 0.5
                    )
            )
        }
    }

    private func toggleOption(question: FfiQuestionItem, option: String) {
        focusedQuestionId = nil
        OrbitHaptics.trigger(.light)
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
        guard !isSubmittingAnswer else { return }
        focusedQuestionId = nil
        isSubmittingAnswer = true
        submitUnlockTask?.cancel()
        submitUnlockTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.submitUnlockNanoseconds)
            guard !Task.isCancelled else { return }
            isSubmittingAnswer = false
            submitUnlockTask = nil
        }

        let payload: [[String]] = questions.map { q in
            let selected = selectedByQuestion[q.id] ?? []
            var list = q.options.filter { selected.contains($0) }
            let orderedSet = Set(list)
            let extras = selected.filter { !orderedSet.contains($0) }.sorted()
            list.append(contentsOf: extras)
            let custom = (customInputByQuestion[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                list.append(custom)
            }
            return list
        }
        onDidSubmit()
        if let onSubmitAnswers {
            onSubmitAnswers(payload) { _ in
                clearSubmitState()
            }
        } else {
            let capturedHostId = hostId
            let capturedAgentId = agentId
            store.answerQuestion(
                hostId: capturedHostId,
                agentId: capturedAgentId,
                requestId: requestId,
                answers: payload
            ) { _, errMsg in
                clearSubmitState()
                if let errMsg, !errMsg.isEmpty,
                   capturedHostId == nil || (store.selectedHostId == capturedHostId && (capturedAgentId == nil || store.selectedAgentId == capturedAgentId)) {
                    store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
                }
            }
        }
    }

    private func clearSubmitState() {
        submitUnlockTask?.cancel()
        submitUnlockTask = nil
        isSubmittingAnswer = false
    }
}
