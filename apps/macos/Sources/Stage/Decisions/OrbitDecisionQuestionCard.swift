import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Multi-Question Interactive Card (1–9 Shortcuts, Recommended Badges, Preserved Custom Drafts)

struct OrbitDecisionQuestionCard: View {
    @Bindable var store: OrbitMacAppStore
    let targetHostId: String
    let targetAgentId: String
    let requestId: String
    let questions: [FfiQuestionItem]
    @Binding var draft: OrbitQuestionDraftState
    let queueIndex: Int
    let queueTotal: Int
    var hasPrimaryPlanApproval: Bool = false
    var shortcutState: OrbitDecisionShortcutState? = nil
    let onStepPrev: () -> Void
    let onStepNext: () -> Void
    let onSubmitted: () -> Void

    @Environment(\.orbitPalette) private var palette
    @FocusState private var focusedCustomIndex: Int?
    @State private var isSubmitting: Bool = false

    private var resolvedAnswers: [[String]] {
        draft.resolveAnswers(for: questions)
    }

    private var answeredCount: Int {
        resolvedAnswers.filter { !$0.isEmpty }.count
    }

    private var canSubmit: Bool {
        !questions.isEmpty && answeredCount == questions.count
    }

    private var singleQuestion: FfiQuestionItem? {
        questions.count == 1 ? questions.first : nil
    }

    var body: some View {
        let _ = bindQuestionShortcuts()

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 7, height: 7)
                OrbitLucideIcon(.messageCircleQuestion, size: 14)
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Clarification Needed"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if questions.count > 1 {
                    Text("\(answeredCount)/\(questions.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgSecondary)
                }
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

            // Questions list
            OrbitMacBoundedScrollBox(maxHeight: 300) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(questions.enumerated()), id: \.element.id) { qIdx, q in
                        questionSection(q, qIdx: qIdx)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            OrbitMacHairline()

            // Footer
            // Note: `1–9` and `⌘↵` are routed through `OrbitDecisionShortcutMonitor`, yielding `⌘↵`
            // whenever `hasPrimaryPlanApproval == true` so Plan Approval and Question Card never collide!
            HStack(spacing: 8) {
                if let single = singleQuestion, !single.options.isEmpty, !canSubmit {
                    let maxDigit = min(9, single.options.count)
                    Text(
                        maxDigit == 1
                            ? OrbitL10n.tr("Press 1 to select or write a custom answer")
                            : OrbitL10n.fmt("Press 1–%d to select or write a custom answer", maxDigit)
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                } else if !hasPrimaryPlanApproval {
                    HStack(spacing: 4) {
                        OrbitDecisionShortcutBadge(keys: "⌘↵")
                        Text(OrbitL10n.tr("Submit"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }
                }

                Spacer()

                Button {
                    submitAnswers()
                } label: {
                    HStack(spacing: 5) {
                        if isSubmitting {
                            OrbitMacActivitySpinner(.inline)
                        }
                        Text(isSubmitting ? OrbitL10n.tr("Submitting…") : OrbitL10n.tr("Submit"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .orbitPointingHandCursor(canSubmit && !isSubmitting)
                .disabled(!canSubmit || isSubmitting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func bindQuestionShortcuts() {
        guard let shortcutState else { return }
        if !isSubmitting, focusedCustomIndex == nil, let single = singleQuestion, !single.options.isEmpty {
            let draftBinding = $draft
            shortcutState.singleQuestionOptions = single.options
            shortcutState.singleQuestionIsMultiSelect = single.isMultiSelect
            shortcutState.onQuestionToggleOption = { option, isMulti in
                draftBinding.wrappedValue.toggleOption(option, at: 0, isMultiSelect: isMulti)
            }
        } else {
            shortcutState.singleQuestionOptions = []
            shortcutState.onQuestionToggleOption = nil
        }

        if canSubmit && !isSubmitting && !hasPrimaryPlanApproval {
            shortcutState.onQuestionSubmit = { submitAnswers() }
        } else {
            shortcutState.onQuestionSubmit = nil
        }
    }

    @ViewBuilder
    private func questionSection(_ q: FfiQuestionItem, qIdx: Int) -> some View {
        let customVal = draft.customAnswers[qIdx] ?? ""
        let hasCustomText = !customVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let chosen = draft.selections[qIdx] ?? []
        let isCustomActive = q.isMultiSelect
            ? hasCustomText
            : ((draft.useCustom[qIdx] ?? (chosen.isEmpty && hasCustomText)) && hasCustomText)

        VStack(alignment: .leading, spacing: 6) {
            if qIdx > 0 {
                OrbitMacHairline()
                    .padding(.bottom, 2)
            }

            if let header = q.header?.trimmingCharacters(in: .whitespacesAndNewlines),
               !header.isEmpty,
               header != q.question.trimmingCharacters(in: .whitespacesAndNewlines) {
                Text(header.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if questions.count > 1 {
                    Text("\(qIdx + 1).")
                        .font(.system(size: 12, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                }
                Text(q.question)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if q.isMultiSelect {
                Text(OrbitL10n.tr("Select all that apply"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }

            VStack(spacing: 0) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { optIdx, rawOption in
                    let isSelected = chosen.contains(rawOption)
                    let parsed = Self.parseOptionDisplay(rawOption)

                    Button {
                        draft.toggleOption(rawOption, at: qIdx, isMultiSelect: q.isMultiSelect)
                        focusedCustomIndex = nil
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: q.isMultiSelect
                                ? (isSelected ? "checkmark.square.fill" : "square")
                                : (isSelected ? "largecircle.fill.circle" : "circle"))
                                .font(.system(size: 13))
                                .foregroundStyle(isSelected ? palette.accentSky : palette.fgSecondary)
                                .padding(.top, 1)

                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(parsed.label)
                                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .multilineTextAlignment(.leading)

                                if parsed.isRecommended {
                                    Text(OrbitL10n.tr("recommended"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.accentSky)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(palette.accentSky.opacity(0.12), in: Capsule())
                                }
                            }

                            Spacer(minLength: 6)

                            if singleQuestion != nil && optIdx < 9 {
                                Text("\(optIdx + 1)")
                                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? palette.accentSky.opacity(0.10) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)

                    OrbitMacHairline()
                }

                // Custom answer row (preserves custom text across option switches & deck pagination!)
                HStack(spacing: 7) {
                    Image(systemName: "pencil")
                        .font(.system(size: 12))
                        .foregroundStyle(isCustomActive ? palette.accentSky : palette.fgMuted)

                    TextField(
                        q.options.isEmpty
                            ? OrbitL10n.tr("Type your answer…")
                            : OrbitL10n.tr("Or type a custom answer…"),
                        text: Binding(
                            get: { draft.customAnswers[qIdx] ?? "" },
                            set: { draft.updateCustom($0, at: qIdx, isMultiSelect: q.isMultiSelect) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(
                        (hasCustomText && !isCustomActive)
                            ? palette.fgSecondary
                            : palette.fgPrimary
                    )
                    .focused($focusedCustomIndex, equals: qIdx)
                    .disabled(isSubmitting)
                    .onChange(of: focusedCustomIndex) { _, newFocus in
                        if newFocus == qIdx {
                            draft.activateCustomIfNonEmpty(at: qIdx, isMultiSelect: q.isMultiSelect)
                        }
                    }
                    .onSubmit {
                        if canSubmit {
                            submitAnswers()
                        } else {
                            focusNextUnanswered(after: qIdx)
                        }
                    }

                    if !customVal.isEmpty && !isSubmitting {
                        Button {
                            draft.updateCustom("", at: qIdx, isMultiSelect: q.isMultiSelect)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Clear custom answer"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(isCustomActive ? palette.accentSky.opacity(0.08) : Color.clear)
            }
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func focusNextUnanswered(after currentIdx: Int) {
        let answers = resolvedAnswers
        for offset in 1..<questions.count {
            let candidate = (currentIdx + offset) % questions.count
            if answers[candidate].isEmpty {
                focusedCustomIndex = candidate
                return
            }
        }
        if currentIdx + 1 < questions.count {
            focusedCustomIndex = currentIdx + 1
        }
    }

    private func submitAnswers() {
        guard canSubmit, !isSubmitting else { return }
        let payload = resolvedAnswers
        isSubmitting = true
        Task { @MainActor in
            let ok = await store.answerPendingQuestionForScope(
                hostId: targetHostId,
                agentId: targetAgentId,
                requestId: requestId,
                answers: payload
            )
            isSubmitting = false
            if ok {
                onSubmitted()
            }
        }
    }

    private static func parseOptionDisplay(_ raw: String) -> (label: String, isRecommended: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let tag = "(recommended)"
        if lower.hasPrefix(tag) {
            let rest = String(trimmed.dropFirst(tag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        if lower.hasSuffix(tag) {
            let rest = String(trimmed.dropLast(tag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        return (trimmed, false)
    }
}
