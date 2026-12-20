import Combine
import SwiftUI

private struct PlanShelfHeaderHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Persistent publisher bag so `SessionPlanShelfView` subscribes ONLY to coarse `planShelfVersion`
/// instead of 30Hz streaming `OrbitStageStreamState.objectWillChange`.
@MainActor
private final class PlanShelfVersionObserver: ObservableObject {
    let planShelfVersion: AnyPublisher<UInt64, Never>

    init(stageState: OrbitStageStreamState) {
        self.planShelfVersion = stageState.$planShelfVersion
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

/// Calm collapsible Session Plan Shelf docked above the composer (matching Desktop `ComposerPlanShelf`).
struct SessionPlanShelfView: View {
    @ObservedObject var store: OrbitIosStore
    let viewportCap: CGFloat
    private let stageState: OrbitStageStreamState
    @StateObject private var versionObserver: PlanShelfVersionObserver
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var observedPlanShelfVersion: UInt64 = 0
    @State private var isExpanded: Bool = false
    @State private var shelfHeaderHeight: CGFloat = OrbitSpacing.hitTarget

    init(store: OrbitIosStore, viewportCap: CGFloat) {
        self._store = ObservedObject(wrappedValue: store)
        self.viewportCap = viewportCap
        self.stageState = store.stageState
        self._versionObserver = StateObject(wrappedValue: PlanShelfVersionObserver(stageState: store.stageState))
    }

    private var planSteps: [SessionPlanStepView] {
        stageState.agentStage?.insights.planSteps ?? []
    }

    @MainActor
    static func hasContent(store: OrbitIosStore) -> Bool {
        store.activePlanShelfEvaluation().visible
    }

    var body: some View {
        let _ = observedPlanShelfVersion
        let steps = planSteps
        let eval = store.activePlanShelfEvaluation()
        Group {
            if viewportCap >= 42, eval.visible {
                let active = steps.first(where: { $0.status == .inProgress })
                let headerTitle = eval.allSettled
                    ? OrbitL10n.tr("Completed")
                    : ((eval.hasRunning ? active?.activeForm : nil) ?? active?.title ?? OrbitL10n.tr("Session Plan"))
                let stepsBudget = min(172, viewportCap - shelfHeaderHeight - OrbitSpacing.xs - 1)
                let canExpandSteps = stepsBudget > 0

                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 0) {
                        Button {
                            guard canExpandSteps else { return }
                            OrbitHaptics.trigger(.light)
                            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                                Group {
                                    if eval.hasFailed {
                                        Image(systemName: "exclamationmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.danger)
                                    } else if eval.allSettled {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.direct)
                                    } else if eval.hasRunning && !isExpanded {
                                        OrbitSpinnerRingView(color: palette.fgPrimary, size: 12)
                                    } else {
                                        Image(systemName: "checklist")
                                            .font(OrbitTypography.iconMicro)
                                            .foregroundStyle(palette.fgSecondary)
                                    }
                                }
                                .frame(width: 16, height: 16)
                                .accessibilityHidden(true)

                                Text(headerTitle)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(eval.allSettled ? palette.direct : palette.fgPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Text("\(eval.done)/\(eval.total)")
                                    .font(OrbitTypography.meta(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgMuted)

                                if canExpandSteps {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.fgMuted)
                                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                                        .animation(
                                            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                                            value: isExpanded
                                        )
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.leading, OrbitSpacing.md)
                            .padding(.trailing, eval.canDismiss ? OrbitSpacing.xs : OrbitSpacing.md)
                            .padding(.vertical, OrbitSpacing.sm)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.99, pressedOpacity: 0.84))
                        .disabled(!canExpandSteps)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(headerTitle)
                        .accessibilityValue(OrbitL10n.fmt("%d of %d completed", eval.done, eval.total))
                        .accessibilityHint(
                            canExpandSteps
                                ? (isExpanded ? OrbitL10n.tr("Collapse Plan") : OrbitL10n.tr("Expand Plan"))
                                : ""
                        )

                        if eval.canDismiss {
                            Button {
                                OrbitHaptics.trigger(.light)
                                isExpanded = false
                                store.dismissActivePlanShelf()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 28, height: 28)
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.92, pressedOpacity: 0.65))
                            .accessibilityLabel(OrbitL10n.tr("Dismiss"))
                        }
                    }
                    .zIndex(1)
                    .background {
                        GeometryReader { geo in
                            Color.clear.preference(key: PlanShelfHeaderHeightKey.self, value: geo.size.height)
                        }
                    }
                    .onPreferenceChange(PlanShelfHeaderHeightKey.self) { next in
                        if abs(shelfHeaderHeight - next) > 0.5 {
                            shelfHeaderHeight = next
                        }
                    }

                    if isExpanded && canExpandSteps {
                        let estimatedStepsHeight =
                            CGFloat(steps.count) * 24
                            + CGFloat(max(0, steps.count - 1)) * (OrbitSpacing.xs + 2)
                            + OrbitSpacing.sm * 2
                        VStack(alignment: .leading, spacing: 0) {
                            OrbitHairline()
                            OrbitBoundedDockScroll(
                                maxHeight: stepsBudget,
                                estimatedHeight: estimatedStepsHeight
                            ) {
                                VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                                    ForEach(steps, id: \.id) { step in
                                        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                            stepStatusIcon(step.status, isActivelyRunning: eval.hasRunning)
                                                .frame(width: 16, height: 16)
                                                .accessibilityHidden(true)

                                            Text(step.title)
                                                .font(OrbitTypography.meta(step.status == .inProgress && eval.hasRunning ? .semibold : .regular))
                                                .foregroundStyle(
                                                    (step.status == .completed || step.status == .skipped)
                                                        ? palette.fgMuted
                                                        : palette.fgPrimary
                                                )
                                                .strikethrough(step.status == .completed || step.status == .skipped)
                                                .multilineTextAlignment(.leading)
                                                .lineLimit(2)

                                            Spacer(minLength: 0)
                                        }
                                        .padding(.vertical, 2)
                                        .accessibilityElement(children: .combine)
                                        .accessibilityLabel("\(step.title), \(stepStatusLabel(step.status, isActivelyRunning: eval.hasRunning))")
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, OrbitSpacing.sm)
                            }
                        }
                        .transition(.orbitDisclosure(reduceMotion: reduceMotion, fadeWhenReduced: true))
                    }
                }
                .background(palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous)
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
                .padding(.horizontal, OrbitDockMetrics.horizontalInset)
                .padding(.top, OrbitSpacing.xs)
                .onAppear {
                    store.markActivePlanObservedLiveIfNeeded()
                    if eval.allSettled || !store.isActiveAgentTurnBusy {
                        isExpanded = false
                    }
                }
                .onChange(of: eval.versionKey) {
                    store.markActivePlanObservedLiveIfNeeded()
                }
                .onChange(of: store.isActiveAgentTurnBusy) { _, busy in
                    store.markActivePlanObservedLiveIfNeeded()
                    if !busy {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            isExpanded = false
                        }
                    }
                }
                .onChange(of: eval.allSettled) { _, settled in
                    if settled {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            isExpanded = false
                        }
                    }
                }
            }
        }
        .onReceive(versionObserver.planShelfVersion) { nextVersion in
            if observedPlanShelfVersion != nextVersion {
                observedPlanShelfVersion = nextVersion
            }
        }
    }

    private func stepStatusLabel(_ status: SessionPlanStepStatus, isActivelyRunning: Bool) -> String {
        switch status {
        case .completed:
            return OrbitL10n.tr("Completed")
        case .inProgress:
            return isActivelyRunning
                ? OrbitL10n.tr("In Progress")
                : OrbitL10n.tr("plan.stepPending", defaultValue: "Pending")
        case .failed:
            return OrbitL10n.tr("Failed")
        case .skipped:
            return OrbitL10n.tr("Skipped")
        case .pending:
            return OrbitL10n.tr("plan.stepPending", defaultValue: "Pending")
        }
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: SessionPlanStepStatus, isActivelyRunning: Bool) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.direct)
        case .inProgress:
            if isActivelyRunning {
                OrbitSpinnerRingView(color: palette.fgPrimary, size: 11)
            } else {
                Image(systemName: "circle")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgFaint)
            }
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.danger)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 12))
                .foregroundStyle(palette.fgFaint)
        }
    }
}
