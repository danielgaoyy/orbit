import AppKit
import Foundation
import SwiftUI

// MARK: - Native macOS Edit Goal Form Sheet & Replace Goal Confirmation Sheet

public struct OrbitMacEditGoalSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacEditGoalRequest
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var objective: String
    @State private var criteriaText: String
    @State private var verifyCommand: String
    @State private var maxIterations: Int
    @State private var maxDurationMinutes: Int
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacEditGoalRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
        let goal = request.goal
        _objective = State(initialValue: goal.objective)
        _criteriaText = State(initialValue: goal.criteria.map(\.label).joined(separator: "\n"))
        _verifyCommand = State(initialValue: goal.verifyCommand ?? "")
        let clampedIter = goal.maxIterations > 0 ? min(200, max(1, Int(goal.maxIterations))) : 25
        _maxIterations = State(initialValue: clampedIter)
        let mins = goal.maxDurationSecs > 0 ? max(5, Int((goal.maxDurationSecs + 59) / 60)) : 60
        _maxDurationMinutes = State(initialValue: min(1_440, mins))
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        let criteriaLines = criteriaText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let canSave = !isSaving && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(spacing: 0) {
            // Sheet Header
            HStack(spacing: 10) {
                Image(systemName: "target")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.fgPrimary)
                    .frame(width: 30, height: 30)
                    .background(pal.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Edit Autonomous Goal"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Adjust objective, criteria, verification command, or run budget."))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(pal.fgMuted)
                        .frame(width: 24, height: 24)
                        .background(pal.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor(!isSaving)
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Objective Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Objective"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextEditor(text: $objective)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 84, maxHeight: 132)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Success Criteria Section
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.tr("Success Criteria (one per line)"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(pal.fgPrimary)
                            Spacer()
                            if !criteriaLines.isEmpty {
                                Text("\(criteriaLines.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(pal.fgMuted)
                            }
                        }

                        TextEditor(text: $criteriaText)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 68, maxHeight: 112)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Verify Command Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Verification Command"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextField(OrbitL10n.tr("e.g. cargo test --workspace"), text: $verifyCommand)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(pal.fgPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Budget Controls (Max Iterations + Max Duration)
                    OrbitMacSurfaceCard(cornerRadius: 10, fill: pal.recessed) {
                        VStack(spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Turns"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Maximum autonomous iterations (1–200)"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxIterations, in: 1...200) {
                                    Text("\(maxIterations)")
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 34, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }

                            OrbitMacHairline()

                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Duration"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Time budget before pausing"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxDurationMinutes, in: 5...1_440, step: 5) {
                                    Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: Int64(maxDurationMinutes) * 60))
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 52, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }
                        }
                        .padding(12)
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(pal.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSaving {
                    OrbitMacActivitySpinner(.compact)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .disabled(isSaving)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Save Changes"),
                    isProminent: true,
                    action: { saveGoal(criteria: criteriaLines) }
                )
                .disabled(!canSave)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 540)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }

    private func saveGoal(criteria: [String]) {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = OrbitL10n.tr("Goal objective is required")
            return
        }
        isSaving = true
        errorMessage = nil
        let clampedIterations = UInt32(min(200, max(1, maxIterations)))
        let durationSecs = UInt64(max(5, maxDurationMinutes)) * 60
        let cleanVerify = verifyCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor in
            let saved = await store.updateGoalSettings(
                hostId: request.hostId,
                goalId: request.goal.goalId,
                objective: trimmed,
                criteria: criteria,
                verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                maxIterations: clampedIterations,
                maxDurationSecs: durationSecs
            )
            isSaving = false
            if saved {
                onDismiss()
            } else {
                errorMessage = store.lastActionError ?? OrbitL10n.tr("Unable to save goal settings")
            }
        }
    }
}

public struct OrbitMacReplaceGoalConfirmSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacReplaceGoalRequest
    public let onConfirm: (() -> Void)?
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isSubmitting: Bool = false

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacReplaceGoalRequest,
        onConfirm: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onConfirm = onConfirm
        self.onDismiss = onDismiss
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.warning)
                    .frame(width: 30, height: 30)
                    .background(pal.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Replace Active Goal?"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Starting a new goal will cancel the current autonomous loop."))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 10) {
                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.recessed) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Current Goal"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.fgMuted)
                        Text(request.currentGoal.objective)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgSecondary)
                            .lineLimit(3)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.elevated) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("New Goal"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.accentSky)
                        Text(request.newObjective)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(pal.fgPrimary)
                            .lineLimit(4)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSubmitting {
                    OrbitMacActivitySpinner(.compact)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Replace Goal"),
                    isProminent: true,
                    action: confirmReplace
                )
                .disabled(isSubmitting)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 460)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
        .orbitSheetBackdropDismissDisabled(isSubmitting)
    }

    private func confirmReplace() {
        guard !isSubmitting else { return }
        if let onConfirm {
            onConfirm()
            onDismiss()
            return
        }
        isSubmitting = true
        Task { @MainActor in
            await store.confirmPendingReplaceGoal(request)
            isSubmitting = false
            onDismiss()
        }
    }
}
