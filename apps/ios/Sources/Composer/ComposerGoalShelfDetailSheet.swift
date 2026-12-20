import SwiftUI

// MARK: - Goal Shelf Expanded Details & Editor Sheet

struct ComposerGoalShelfDetailContent: View {
    let goal: FfiGoalRunRecord
    let pendingControlAction: FfiGoalControlAction?
    let onControl: (FfiGoalControlAction) -> Void
    let onRequestStop: () -> Void
    let onEdit: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let showActions = goal.status != .succeeded
        let isControlBusy = pendingControlAction != nil

        VStack(alignment: .leading, spacing: showActions ? OrbitSpacing.xs : OrbitSpacing.sm) {
            ViewThatFits(in: .vertical) {
                goalDetails
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    goalDetails
                }
                .scrollDismissesKeyboard(.never)
            }
            .frame(maxHeight: verticalSizeClass == .compact ? 96 : 156)

            if showActions {
                HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                    OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: 0, alignment: .leading) {
                        if goal.status == .paused {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Resume"),
                                weight: .semibold,
                                foreground: palette.onPrimary,
                                background: palette.primary,
                                isBusy: pendingControlAction == .resume,
                                isDisabled: isControlBusy
                            ) {
                                onControl(.resume)
                            }
                        } else {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Pause"),
                                weight: .medium,
                                foreground: palette.fgPrimary,
                                background: palette.subtleFill,
                                isBusy: pendingControlAction == .pause,
                                isDisabled: isControlBusy
                            ) {
                                onControl(.pause)
                            }
                        }

                        actionCapsuleButton(
                            title: OrbitL10n.tr("Stop"),
                            weight: .medium,
                            foreground: palette.danger,
                            background: palette.danger.opacity(0.11),
                            isBusy: pendingControlAction == .cancel,
                            isDisabled: isControlBusy
                        ) {
                            onRequestStop()
                        }

                        if let vc = goal.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !vc.isEmpty,
                           goal.status == .running || goal.status == .paused {
                            actionCapsuleButton(
                                title: OrbitL10n.tr("Verify"),
                                weight: .medium,
                                foreground: palette.fgPrimary,
                                background: palette.subtleFill,
                                isBusy: pendingControlAction == .verifyNow,
                                isDisabled: isControlBusy
                            ) {
                                onControl(.verifyNow)
                            }
                        }

                        actionCapsuleButton(
                            title: OrbitL10n.tr("Edit"),
                            weight: .medium,
                            foreground: palette.fgSecondary,
                            background: palette.subtleFill,
                            isBusy: false,
                            isDisabled: isControlBusy
                        ) {
                            onEdit()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if goal.maxIterations > 0 {
                        Text("#\(goal.currentIteration)/\(goal.maxIterations)")
                            .font(OrbitTypography.code(.regular).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel(
                                OrbitL10n.fmt(
                                    "Iteration %d of %d",
                                    Int(goal.currentIteration),
                                    Int(goal.maxIterations)
                                )
                            )
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.md)
        .padding(.bottom, showActions ? 6 : OrbitSpacing.md)
    }

    /// Visually `>=32pt` capsule with symmetric vertical padding centered inside a `>=44x44pt` hit target.
    private func actionCapsuleButton(
        title: String,
        weight: Font.Weight,
        foreground: Color,
        background: Color,
        isBusy: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isBusy {
                    OrbitSpinnerRingView(color: foreground, size: 11)
                }
                Text(title)
                    .font(OrbitTypography.meta(weight))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .background(background, in: Capsule())
            .opacity(isDisabled && !isBusy ? 0.55 : 1.0)
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(GoalShelfPressStyle())
        .disabled(isDisabled)
    }

    private var goalDetails: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(goal.objective)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if goal.status == .paused,
               let reason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                Text(reason)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !goal.criteria.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(goal.criteria.enumerated()), id: \.offset) { _, criterion in
                        HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                            Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(criterion.passed ? palette.direct : palette.fgMuted)
                                .accessibilityHidden(true)

                            Text(criterion.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgPrimary)
                                .strikethrough(criterion.passed)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(criterion.label)
                        .accessibilityValue(
                            criterion.passed
                                ? OrbitL10n.tr("Completed")
                                : OrbitL10n.tr("Pending")
                        )
                    }
                }
            }

            if let vc = goal.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !vc.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                    Text(vc)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }

            if let output = goal.lastVerifyOutput?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                Text(output)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(goal.status == .succeeded ? palette.direct : palette.fgMuted)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ComposerGoalEditorSheet: View {
    @Binding var objective: String
    @Binding var criteriaText: String
    @Binding var verifyCommand: String
    @Binding var maxIterationsText: String
    let isSaving: Bool
    let onCancel: () -> Void
    let onSave: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        NavigationStack {
            Form {
                Section(OrbitL10n.tr("Objective")) {
                    TextField(OrbitL10n.tr("Goal objective"), text: $objective, axis: .vertical)
                        .lineLimit(1...4)
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Criteria (one per line)")) {
                    TextField(OrbitL10n.tr("Acceptance criteria…"), text: $criteriaText, axis: .vertical)
                        .lineLimit(3...8)
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Verification Command (optional)")) {
                    TextField(OrbitL10n.tr("e.g. cargo test --workspace"), text: $verifyCommand)
                        .font(OrbitTypography.code(.regular))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .listRowBackground(palette.elevated)

                Section(OrbitL10n.tr("Max Iterations (1–200)")) {
                    TextField("25", text: $maxIterationsText)
                        .keyboardType(.numberPad)
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                }
                .listRowBackground(palette.elevated)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas)
            .navigationTitle(OrbitL10n.tr("Edit Goal"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"), action: onSave)
                        .disabled(isSaving || objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .environment(\.orbitPalette, palette)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isSaving)
    }
}
