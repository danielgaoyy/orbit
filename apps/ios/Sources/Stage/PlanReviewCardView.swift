import SwiftUI

private struct PlanReviewHeaderHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PlanReviewControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PlanShelfHeaderHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Dedicated inline Plan Review Card matching Desktop's `PlanReviewCard` safety contract:
/// - Previews the proposed plan and edits Markdown in a sheet
/// - Surfaces plan file path and requested `allowedPrompts`
/// - Actions: Approve & Build (with execution mode switch), Request Revisions, Dismiss
/// - Never included in blind batch approvals.
struct PlanReviewCardView: View {
    @ObservedObject var store: OrbitIosStore
    let plan: OrbitParsedPlanApproval
    let queuePosition: Int
    let totalQueued: Int
    let isSubmitting: Bool
    var viewportBudget: CGFloat = 320
    var isEditorPresented: Binding<Bool> = .constant(false)
    var scopedCwd: String? = nil
    var scopedMode: FfiSessionMode? = nil
    let onStepQueue: (Int) -> Void
    let onResolvePlan: (PlanApprovalAction, String?, String?, FfiSessionMode?) -> Void

    @Environment(\.orbitPalette) private var palette
    private enum Editor: String, Identifiable {
        case markdown
        case feedback

        var id: String { rawValue }
        var title: String {
            switch self {
            case .markdown: return OrbitL10n.tr("Edit Plan")
            case .feedback: return OrbitL10n.tr("Request Revisions")
            }
        }
    }

    @State private var editor: Editor?
    @State private var editedMarkdown = ""
    @State private var draft = ""
    @State private var targetMode: FfiSessionMode = .acceptEdits
    @State private var didSelectTargetMode: Bool = false
    @State private var isExpanded: Bool = false
    @State private var preview: (text: String, blocks: [FfiRichBlock])?
    @State private var headerHeight: CGFloat = 0
    @State private var controlsHeight: CGFloat = 0

    private var previewHeight: CGFloat {
        guard headerHeight > 0, controlsHeight > 0 else { return 0 }
        let chromeHeight = headerHeight + controlsHeight + 2 * OrbitSpacing.md + 2 * OrbitSpacing.sm + 16
        let remaining = viewportBudget - chromeHeight
        return remaining >= 28 ? min(isExpanded ? 172 : 104, remaining) : 0
    }

    private var isModified: Bool {
        let orig = plan.planMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let cur = editedMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return !cur.isEmpty && cur != orig
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            // Header
            HStack(spacing: OrbitSpacing.xs + 2) {
                Image(systemName: "list.bullet.clipboard")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.accentSky)

                VStack(alignment: .leading, spacing: 1) {
                    Text(plan.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let path = plan.planFilePath, !path.isEmpty {
                        let effectiveCwd = (scopedCwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                            ? scopedCwd!
                            : store.activeCwd
                        Text(OrbitPathLogic.stripWorkspacePrefix(path, cwd: effectiveCwd))
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    draft = editedMarkdown.isEmpty ? plan.planMarkdown : editedMarkdown
                    openEditor(.markdown)
                } label: {
                    Text(OrbitL10n.tr("Edit"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                Button {
                    withAnimation(OrbitMotion.ui) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 28, height: 28)
                        .background(palette.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? OrbitL10n.tr("Collapse Plan") : OrbitL10n.tr("Expand Plan"))

                if totalQueued > 1 {
                    HStack(spacing: 2) {
                        Button { onStepQueue(-1) } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 24)
                        }
                        .buttonStyle(.plain)
                        Text("\(queuePosition)/\(totalQueued)")
                            .font(OrbitTypography.meta(.semibold))
                        Button { onStepQueue(1) } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 24)
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
            }
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: PlanReviewHeaderHeightKey.self, value: geo.size.height)
                }
            }
            .onPreferenceChange(PlanReviewHeaderHeightKey.self) { headerHeight = $0 }

            let previewHeight = self.previewHeight
            if previewHeight > 0 {
                let bodyText = editedMarkdown.isEmpty ? plan.planMarkdown : editedMarkdown
                OrbitBoundedDockScroll(maxHeight: previewHeight) {
                    RichMarkdownView(
                        blocks: preview?.text == bodyText ? preview?.blocks ?? [] : [],
                        fallbackText: bodyText
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(OrbitSpacing.sm + 2)
                }
                .task(id: bodyText) {
                    let parsed = await Task.detached(priority: .userInitiated) {
                        parseMarkdownPreview(markdown: bodyText, streaming: false)
                    }.value
                    guard !Task.isCancelled else { return }
                    preview = (bodyText, parsed)
                }
                .background(palette.recessed)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                // Requested Allowed Prompts
                if !plan.allowedPrompts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Requested Permissions"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(plan.allowedPrompts, id: \.self) { perm in
                                    Text(perm)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(palette.subtleFill, in: Capsule())
                                }
                            }
                        }
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Execution Mode"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        modePill(.acceptEdits, label: OrbitL10n.tr("Accept Edits"))
                        modePill(.default, label: OrbitL10n.tr("Always Ask"))
                        modePill(.auto, label: OrbitL10n.tr("Auto (Guardian)"))
                        Button {
                            didSelectTargetMode = false
                        } label: {
                            Text(OrbitL10n.tr("Restore previous"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 8)
                                .frame(minHeight: 24)
                                .background(didSelectTargetMode ? palette.subtleFill : palette.activeRowFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(didSelectTargetMode ? [] : .isSelected)
                    }
                }

                HStack(spacing: OrbitSpacing.sm) {
                    Button {
                        onResolvePlan(.dismiss, nil, nil, nil)
                    } label: {
                        Text(OrbitL10n.tr("Dismiss"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        draft = ""
                        openEditor(.feedback)
                    } label: {
                        Text(OrbitL10n.tr("Request Revisions"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onResolvePlan(
                            .approveAndBuild,
                            isModified ? editedMarkdown : nil,
                            nil,
                            didSelectTargetMode ? targetMode : nil
                        )
                    } label: {
                        Text(OrbitL10n.tr("Approve & Build"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.onPrimary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .multilineTextAlignment(.center)
                .disabled(isSubmitting)
                .opacity(isSubmitting ? 0.6 : 1.0)
            }
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: PlanReviewControlsHeightKey.self, value: geo.size.height)
                }
            }
            .onPreferenceChange(PlanReviewControlsHeightKey.self) { controlsHeight = $0 }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(palette.accentSky.opacity(0.35), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.16 : 0.08), radius: 8, y: 2)
        .onAppear(perform: resetPlan)
        .onDisappear {
            if editor != nil { isEditorPresented.wrappedValue = false }
        }
        .onChange(of: plan.requestId) { _ in
            editor = nil
            resetPlan()
        }
        .sheet(item: $editor, onDismiss: { isEditorPresented.wrappedValue = false }) { editor in
            editorSheet(editor)
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    private func resetPlan() {
        editedMarkdown = plan.planMarkdown
        didSelectTargetMode = false
        let baseMode = scopedMode ?? store.selectedMode
        targetMode = baseMode == .plan
            ? store.defaultPermissionMode
            : OrbitFormatters.normalizePermissionMode(baseMode)
        isExpanded = false
    }

    private func openEditor(_ next: Editor) {
        isEditorPresented.wrappedValue = true
        editor = next
    }

    private func editorSheet(_ current: Editor) -> some View {
        let cleanDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let canConfirm = !cleanDraft.isEmpty || (current == .feedback && isModified)
        return VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            Text(current.title)
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .accessibilityAddTraits(.isHeader)

            // TextEditor scrolls within the space left by the keyboard and fixed action bar.
            TextEditor(text: $draft)
                .font(current == .markdown ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .padding(OrbitSpacing.xs)
                .frame(maxHeight: .infinity)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityLabel(current.title)
                .overlay(alignment: .topLeading) {
                    if current == .feedback && draft.isEmpty {
                        Text(OrbitL10n.tr("Describe requested changes to this plan…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .padding(12)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    editor = nil
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    editor = nil
                    if current == .markdown {
                        editedMarkdown = draft
                    } else {
                        onResolvePlan(.requestChanges, isModified ? editedMarkdown : nil,
                                      cleanDraft.isEmpty ? nil : cleanDraft, nil)
                    }
                } label: {
                    Text(current == .markdown ? OrbitL10n.tr("Save") : OrbitL10n.tr("Send Revisions"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(canConfirm ? palette.onPrimary : palette.fgMuted)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(canConfirm ? palette.primary : palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm || isSubmitting)
            }
            .layoutPriority(1)
        }
        .padding(OrbitSpacing.lg)
        .background(palette.canvas.ignoresSafeArea())
    }

    private func modePill(_ mode: FfiSessionMode, label: String) -> some View {
        let selected = didSelectTargetMode && OrbitFormatters.normalizePermissionMode(targetMode) == mode
        return Button {
            store.hapticLight()
            if selected {
                didSelectTargetMode = false
            } else {
                targetMode = mode
                didSelectTargetMode = true
            }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(selected ? palette.activeRowFill : palette.subtleFill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct OrbitDockContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Shrinks to short content while reserving scrolling for content that exceeds the viewport budget.
struct OrbitBoundedDockScroll<Content: View>: View {
    let maxHeight: CGFloat
    private let content: () -> Content
    @State private var contentHeight: CGFloat?

    init(maxHeight: CGFloat, @ViewBuilder content: @escaping () -> Content) {
        self.maxHeight = maxHeight
        self.content = content
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            content()
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitDockContentHeightKey.self, value: geo.size.height)
                    }
                }
        }
        .onPreferenceChange(OrbitDockContentHeightKey.self) { contentHeight = $0 }
        .transformPreference(OrbitDockContentHeightKey.self) { $0 = 0 }
        .scrollDismissesKeyboard(.interactively)
        .frame(height: max(0, min(maxHeight, contentHeight ?? maxHeight)))
    }
}

/// Calm collapsible Session Plan Shelf docked above the composer (matching Desktop `ComposerPlanShelf`).
struct SessionPlanShelfView: View {
    @ObservedObject var store: OrbitIosStore
    let viewportCap: CGFloat
    @ObservedObject private var stageState: OrbitStageStreamState
    @Environment(\.orbitPalette) private var palette
    @State private var isExpanded: Bool = false

    init(store: OrbitIosStore, viewportCap: CGFloat) {
        self.store = store
        self.viewportCap = viewportCap
        self._stageState = ObservedObject(wrappedValue: store.stageState)
    }

    private var planSteps: [SessionPlanStepView] {
        stageState.agentStage?.insights.planSteps ?? []
    }

    private var completedCount: Int {
        planSteps.filter { $0.status == .completed }.count
    }

    private var activeStep: SessionPlanStepView? {
        planSteps.first(where: { $0.status == .inProgress })
    }

    @State private var shelfHeaderHeight: CGFloat = 38

    @MainActor
    static func hasContent(store: OrbitIosStore) -> Bool {
        let steps = store.stageState.agentStage?.insights.planSteps ?? []
        return !steps.isEmpty && (store.isActiveAgentTurnBusy || steps.contains { $0.status != .completed })
    }

    var body: some View {
        if viewportCap >= 38 + OrbitSpacing.xs, Self.hasContent(store: store) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    store.hapticLight()
                    withAnimation(OrbitMotion.ui) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        if activeStep != nil {
                            OrbitSpinnerRingView(color: palette.fgPrimary, size: 12)
                        } else {
                            Image(systemName: "checklist")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Text(activeStep?.activeForm ?? activeStep?.title ?? OrbitL10n.tr("Session Plan"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("\(completedCount)/\(planSteps.count)")
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(minHeight: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: PlanShelfHeaderHeightKey.self, value: geo.size.height)
                    }
                }
                .onPreferenceChange(PlanShelfHeaderHeightKey.self) { shelfHeaderHeight = $0 }

                let stepsBudget = min(172, viewportCap - shelfHeaderHeight - OrbitSpacing.xs - 1)
                if isExpanded && stepsBudget > 0 {
                    OrbitHairline()
                    OrbitBoundedDockScroll(maxHeight: stepsBudget) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(planSteps, id: \.id) { step in
                                HStack(alignment: .top, spacing: 8) {
                                    stepStatusIcon(step.status)
                                        .padding(.top, 2)
                                    Text(step.title)
                                        .font(OrbitTypography.meta(step.status == .inProgress ? .semibold : .regular))
                                        .foregroundStyle(step.status == .completed ? palette.fgMuted : palette.fgPrimary)
                                        .strikethrough(step.status == .completed || step.status == .skipped)
                                        .lineLimit(2)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, OrbitSpacing.sm)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(palette.isDark ? 0.16 : 0.06), radius: 8, y: 2)
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.xs)
        }
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: SessionPlanStepStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.direct)
        case .inProgress:
            OrbitSpinnerRingView(color: palette.fgPrimary, size: 11)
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
