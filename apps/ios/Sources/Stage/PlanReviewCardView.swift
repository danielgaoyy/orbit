import SwiftUI

// MARK: - Shared Dock Geometry, Press State & Horizontal Scroll Primitives

enum OrbitDockMetrics {
    /// Flush horizontal outer inset matching `OmniComposerView` (`16pt`).
    static let horizontalInset: CGFloat = OrbitSpacing.lg
    /// Concentric card geometry matching `OmniComposerView`: `24 = 12 (inner) + 12 (padding)`.
    static let cardOuterRadius: CGFloat = 24
    static let cardPadding: CGFloat = OrbitSpacing.md
    static let cardInnerRadius: CGFloat = 12
    /// Compact card radius for `SessionPlanShelfView` and subagent approval rows.
    static let compactCardOuterRadius: CGFloat = 16
    /// Bottom clearance inside `OrbitBoundedDockScroll` so card shadows are never clipped.
    static let cardShadowClearanceBottom: CGFloat = OrbitSpacing.sm
    static let cardShadowRadius: CGFloat = 8
    static let cardShadowY: CGFloat = 2

    static func cardBorderWidth(isDark: Bool) -> CGFloat {
        isDark ? 0.75 : 0.5
    }

    static func cardShadowColor(palette: OrbitPalette) -> Color {
        palette.isDark
            ? Color.black.opacity(0.20)
            : palette.fgPrimary.opacity(0.043)
    }
}

/// Restrained tactile press feedback shared across dock, plan review, and gallery buttons.
/// Honors `accessibilityReduceMotion` (opacity-only when enabled) and defers to native Liquid Glass
/// interactive feedback on iOS 26+ when `usesNativeGlass` is true.
struct OrbitDockPressableButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    var pressedOpacity: Double = 0.80
    var usesNativeGlass: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if usesNativeGlass {
                configuration.label
            } else {
                tactileBody(configuration)
            }
        } else {
            tactileBody(configuration)
        }
        #else
        tactileBody(configuration)
        #endif
    }

    private func tactileBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

private struct OrbitDockHScrollViewportWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct OrbitDockHScrollContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Native `UIScrollView`-backed horizontal strip with size-based bounce and subtle trailing overflow fade.
/// Because it uses a native horizontal `UIScrollView`, `DrawerEdgePanBridge.Coordinator` arbitrates
/// left-edge drawer opens and mid-drag reversals via `OrbitDrawerGestureArbitration` automatically.
struct OrbitDockHorizontalScrollView<Content: View>: View {
    var showsOverflowFade: Bool = true
    @ViewBuilder let content: () -> Content

    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    private var hasHorizontalOverflow: Bool {
        showsOverflowFade && viewportWidth > 0 && contentWidth > viewportWidth + 2
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitDockHScrollContentWidthKey.self, value: geo.size.width)
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: OrbitDockHScrollViewportWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(OrbitDockHScrollViewportWidthKey.self) { next in
            if abs(next - viewportWidth) > 0.5 {
                viewportWidth = next
            }
        }
        .onPreferenceChange(OrbitDockHScrollContentWidthKey.self) { next in
            if abs(next - contentWidth) > 0.5 {
                contentWidth = next
            }
        }
        .transformPreference(OrbitDockHScrollViewportWidthKey.self) { $0 = 0 }
        .transformPreference(OrbitDockHScrollContentWidthKey.self) { $0 = 0 }
        .mask {
            if hasHorizontalOverflow {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [Color.black, Color.black.opacity(0.18)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 16)
                }
            } else {
                Color.black
            }
        }
    }
}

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
/// - Previews the proposed plan and edits Markdown in a native `NavigationStack` sheet
/// - Surfaces plan file path and requested `allowedPrompts`
/// - Actions: Approve & Build (with execution mode switch), Request Revisions, Dismiss
/// - Never included in blind batch approvals.
struct PlanReviewCardView: View {
    let store: OrbitIosStore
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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

    private static let collapsedPreviewCap: CGFloat = 104
    private static let expandedPreviewCap: CGFloat = 172

    @State private var editor: Editor?
    @State private var editedMarkdown = ""
    @State private var draft = ""
    @State private var targetMode: FfiSessionMode = .acceptEdits
    @State private var didSelectTargetMode: Bool = false
    @State private var isExpanded: Bool = false
    @State private var preview: (text: String, blocks: [FfiRichBlock])?
    @State private var headerHeight: CGFloat = 0
    @State private var controlsHeight: CGFloat = 0
    @State private var previewContentHeight: CGFloat = 0

    private var remainingPreviewBudget: CGFloat {
        guard headerHeight > 0, controlsHeight > 0 else { return 0 }
        let chromeHeight = headerHeight + controlsHeight + 2 * OrbitDockMetrics.cardPadding + 2 * OrbitSpacing.sm + 16
        return max(0, viewportBudget - chromeHeight)
    }

    private var previewHeight: CGFloat {
        let remaining = remainingPreviewBudget
        guard remaining >= 28 else { return 0 }
        let cap = isExpanded ? Self.expandedPreviewCap : Self.collapsedPreviewCap
        return min(cap, remaining)
    }

    /// Shows the Expand/Collapse control only when toggling actually grows or collapses rendered preview height.
    private var canToggleExpand: Bool {
        if isExpanded { return true }
        let remaining = remainingPreviewBudget
        let collapsed = min(Self.collapsedPreviewCap, remaining)
        let expanded = min(Self.expandedPreviewCap, remaining)
        return expanded > collapsed + 8 && previewContentHeight > collapsed + 4
    }

    private var isModified: Bool {
        let orig = plan.planMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let cur = editedMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return !cur.isEmpty && cur != orig
    }

    private var effectiveWorkspaceCwd: String {
        let trimmed = scopedCwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? store.activeCwd : trimmed
    }

    var body: some View {
        let modified = isModified
        let resolvedPreviewHeight = previewHeight
        let showExpandButton = canToggleExpand
        let bodyText = editedMarkdown.isEmpty ? plan.planMarkdown : editedMarkdown

        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            // Header
            HStack(alignment: .center, spacing: OrbitSpacing.xs) {
                Image(systemName: "list.bullet.clipboard")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.accentSky)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let path = plan.planFilePath, !path.isEmpty {
                        let stripped = OrbitPathLogic.stripWorkspacePrefix(path, cwd: effectiveWorkspaceCwd)
                        Text(modified ? "\(stripped) · \(OrbitL10n.tr("Edited"))" : stripped)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if modified {
                        Text(OrbitL10n.tr("Edited"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.light)
                        draft = bodyText
                        openEditor(.markdown)
                    } label: {
                        Text(OrbitL10n.tr("Edit"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 10)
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
                    .disabled(isSubmitting)
                    .accessibilityLabel(OrbitL10n.tr("Edit Plan"))
                    .accessibilityValue(modified ? OrbitL10n.tr("Edited") : "")

                    if showExpandButton {
                        Button {
                            OrbitHaptics.trigger(.light)
                            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                isExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(width: 28, height: 28)
                                .background(palette.subtleFill, in: Circle())
                                .overlay(
                                    Circle()
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle())
                        .accessibilityLabel(isExpanded ? OrbitL10n.tr("Collapse Plan") : OrbitL10n.tr("Expand Plan"))
                    }

                    if totalQueued > 1 {
                        DecisionQueueStepperPill(
                            position: queuePosition,
                            total: totalQueued,
                            accent: palette.accentSky,
                            onStep: onStepQueue
                        )
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: PlanReviewHeaderHeightKey.self, value: geo.size.height)
                }
            }
            .onPreferenceChange(PlanReviewHeaderHeightKey.self) { next in
                if abs(headerHeight - next) > 0.5 {
                    headerHeight = next
                }
            }

            if resolvedPreviewHeight > 0 {
                OrbitBoundedDockScroll(
                    maxHeight: resolvedPreviewHeight,
                    onContentHeightChange: { next in
                        if abs(previewContentHeight - next) > 0.5 {
                            previewContentHeight = next
                        }
                    }
                ) {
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
                .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                // Requested Allowed Prompts
                if !plan.allowedPrompts.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Requested Permissions"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgMuted)

                        OrbitDockHorizontalScrollView {
                            HStack(spacing: 6) {
                                ForEach(plan.allowedPrompts, id: \.self) { perm in
                                    Text(perm)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgSecondary)
                                        .padding(.horizontal, OrbitSpacing.sm)
                                        .padding(.vertical, OrbitSpacing.xs)
                                        .background(palette.subtleFill, in: Capsule())
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                                        )
                                }
                            }
                        }
                    }
                    .padding(.bottom, OrbitSpacing.xs)
                }

                OrbitDockHorizontalScrollView {
                    HStack(spacing: 6) {
                        Text(OrbitL10n.tr("Execution Mode"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.trailing, 2)

                        modePill(.acceptEdits, label: OrbitL10n.tr("Accept Edits"))
                        modePill(.default, label: OrbitL10n.tr("Always Ask"))
                        modePill(.auto, label: OrbitL10n.tr("Auto (Guardian)"))

                        Button {
                            OrbitHaptics.trigger(.light)
                            didSelectTargetMode = false
                        } label: {
                            let isDefaultSelected = !didSelectTargetMode
                            Text(OrbitL10n.tr("Restore previous"))
                                .font(OrbitTypography.meta(isDefaultSelected ? .semibold : .medium))
                                .foregroundStyle(isDefaultSelected ? palette.fgPrimary : palette.fgMuted)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(
                                    isDefaultSelected ? palette.activeRowFill : palette.subtleFill,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isDefaultSelected ? palette.borderDefault : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                )
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle())
                        .accessibilityAddTraits(didSelectTargetMode ? [] : .isSelected)
                    }
                }

                approvalActions(isModified: modified)
                    .disabled(isSubmitting)
                    .opacity(isSubmitting ? 0.6 : 1.0)
            }
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: PlanReviewControlsHeightKey.self, value: geo.size.height)
                }
            }
            .onPreferenceChange(PlanReviewControlsHeightKey.self) { next in
                if abs(controlsHeight - next) > 0.5 {
                    controlsHeight = next
                }
            }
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
        .onAppear(perform: resetPlan)
        .onDisappear {
            if editor != nil { isEditorPresented.wrappedValue = false }
        }
        .onChange(of: plan.requestId) { _ in
            if editor != nil {
                editor = nil
                isEditorPresented.wrappedValue = false
            }
            resetPlan()
        }
        .sheet(item: $editor, onDismiss: {
            isEditorPresented.wrappedValue = false
        }) { currentEditor in
            PlanReviewEditorSheetView(
                title: currentEditor.title,
                confirmTitle: currentEditor == .markdown ? OrbitL10n.tr("Save") : OrbitL10n.tr("Send Revisions"),
                placeholder: currentEditor == .feedback ? OrbitL10n.tr("Describe requested changes to this plan…") : nil,
                isMonospaced: currentEditor == .markdown,
                autoFocus: currentEditor == .feedback,
                allowEmptyConfirm: currentEditor == .feedback && isModified,
                isSubmitting: isSubmitting,
                initialText: draft,
                onCancel: {
                    editor = nil
                },
                onConfirm: { finalText in
                    editor = nil
                    draft = finalText
                    if currentEditor == .markdown {
                        editedMarkdown = finalText
                    } else {
                        let clean = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                        onResolvePlan(
                            .requestChanges,
                            isModified ? editedMarkdown : nil,
                            clean.isEmpty ? nil : clean,
                            nil
                        )
                    }
                }
            )
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func approvalActions(isModified: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: OrbitSpacing.sm) {
                dismissButton(singleLine: true)
                revisionsButton(singleLine: true, expandWidth: true)
                approveButton(isModified: isModified, singleLine: true)
            }

            VStack(spacing: OrbitSpacing.sm) {
                HStack(spacing: OrbitSpacing.sm) {
                    dismissButton(singleLine: false, expandWidth: true)
                    revisionsButton(singleLine: false, expandWidth: true)
                }
                approveButton(isModified: isModified, singleLine: false)
            }
        }
    }

    private func dismissButton(singleLine: Bool, expandWidth: Bool = false) -> some View {
        Button {
            OrbitHaptics.trigger(.light)
            onResolvePlan(.dismiss, nil, nil, nil)
        } label: {
            Text(OrbitL10n.tr("Dismiss"))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(singleLine ? 1 : 2)
                .fixedSize(horizontal: singleLine, vertical: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: expandWidth ? .infinity : nil, minHeight: OrbitSpacing.hitTarget)
                .background(
                    palette.subtleFill,
                    in: RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
    }

    private func revisionsButton(singleLine: Bool, expandWidth: Bool) -> some View {
        Button {
            OrbitHaptics.trigger(.light)
            draft = ""
            openEditor(.feedback)
        } label: {
            Text(OrbitL10n.tr("Request Revisions"))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(singleLine ? 1 : 2)
                .fixedSize(horizontal: singleLine, vertical: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: expandWidth ? .infinity : nil, minHeight: OrbitSpacing.hitTarget)
                .background(
                    palette.subtleFill,
                    in: RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                        .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
    }

    private func approveButton(isModified: Bool, singleLine: Bool) -> some View {
        Button {
            OrbitHaptics.trigger(.action)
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
                .lineLimit(singleLine ? 1 : 2)
                .fixedSize(horizontal: singleLine, vertical: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .background(
                    palette.primary,
                    in: RoundedRectangle(cornerRadius: OrbitDockMetrics.cardInnerRadius, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
    }

    private func resetPlan() {
        editedMarkdown = plan.planMarkdown
        didSelectTargetMode = false
        let baseMode = scopedMode ?? store.selectedMode
        targetMode = baseMode == .plan
            ? store.defaultPermissionMode
            : OrbitFormatters.normalizePermissionMode(baseMode)
        isExpanded = false
        previewContentHeight = 0
    }

    private func openEditor(_ next: Editor) {
        isEditorPresented.wrappedValue = true
        editor = next
    }

    private func modePill(_ mode: FfiSessionMode, label: String) -> some View {
        let selected = didSelectTargetMode && OrbitFormatters.normalizePermissionMode(targetMode) == mode
        return Button {
            OrbitHaptics.trigger(.light)
            if selected {
                didSelectTargetMode = false
            } else {
                targetMode = mode
                didSelectTargetMode = true
            }
        } label: {
            Text(label)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(selected ? palette.activeRowFill : palette.subtleFill, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(selected ? palette.borderDefault : palette.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitDockPressableButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PlanReviewEditorSheetView: View {
    let title: String
    let confirmTitle: String
    let placeholder: String?
    let isMonospaced: Bool
    let autoFocus: Bool
    let allowEmptyConfirm: Bool
    let isSubmitting: Bool
    let onCancel: () -> Void
    let onConfirm: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    @FocusState private var isFocused: Bool
    @State private var text: String

    init(
        title: String,
        confirmTitle: String,
        placeholder: String?,
        isMonospaced: Bool,
        autoFocus: Bool,
        allowEmptyConfirm: Bool,
        isSubmitting: Bool,
        initialText: String,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (String) -> Void
    ) {
        self.title = title
        self.confirmTitle = confirmTitle
        self.placeholder = placeholder
        self.isMonospaced = isMonospaced
        self.autoFocus = autoFocus
        self.allowEmptyConfirm = allowEmptyConfirm
        self.isSubmitting = isSubmitting
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self._text = State(initialValue: initialText)
    }

    private var canConfirm: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || allowEmptyConfirm
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .focused($isFocused)
                .font(isMonospaced ? OrbitTypography.code(.regular) : OrbitTypography.body(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .padding(OrbitSpacing.sm)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    palette.elevated,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .overlay(alignment: .topLeading) {
                    if let placeholder, text.isEmpty {
                        Text(placeholder)
                            .font(OrbitTypography.body(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.sm + 5)
                            .padding(.vertical, OrbitSpacing.sm + 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(title)
                .padding(OrbitSpacing.lg)
                .background(palette.groupedCanvas.ignoresSafeArea())
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(OrbitL10n.tr("Cancel")) {
                            isFocused = false
                            onCancel()
                        }
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        Button(confirmTitle) {
                            isFocused = false
                            onConfirm(text)
                        }
                        .fontWeight(.semibold)
                        .disabled(!canConfirm || isSubmitting)
                    }

                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button(OrbitL10n.tr("Done")) {
                            isFocused = false
                        }
                        .fontWeight(.semibold)
                    }
                }
                .onAppear {
                    if autoFocus {
                        isFocused = true
                    }
                }
        }
    }
}

/// Shrinks to short content while disabling scrolling until content exceeds `maxHeight`,
/// avoiding unnecessary nested vertical `ScrollView` contention.
struct OrbitBoundedDockScroll<Content: View>: View {
    let maxHeight: CGFloat
    var estimatedHeight: CGFloat? = nil
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    private let content: () -> Content
    @State private var contentHeight: CGFloat?

    init(
        maxHeight: CGFloat,
        estimatedHeight: CGFloat? = nil,
        onContentHeightChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.maxHeight = maxHeight
        self.estimatedHeight = estimatedHeight
        self.onContentHeightChange = onContentHeightChange
        self.content = content
    }

    private var resolvedHeight: CGFloat {
        let target = contentHeight ?? estimatedHeight ?? maxHeight
        return max(0, min(maxHeight, target))
    }

    private var isScrollable: Bool {
        let measured = contentHeight ?? estimatedHeight ?? 0
        return measured > maxHeight + 0.5
    }

    private func recordMeasuredHeight(_ rawHeight: CGFloat) {
        let normalized = max(0, rawHeight)
        if let current = contentHeight, abs(current - normalized) <= 0.5 {
            return
        }
        let isInitial = contentHeight == nil
        if isInitial {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                contentHeight = normalized
            }
        } else {
            contentHeight = normalized
        }
        onContentHeightChange?(normalized)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: isScrollable) {
            content()
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { recordMeasuredHeight(geo.size.height) }
                            .onChange(of: geo.size.height) { next in
                                recordMeasuredHeight(next)
                            }
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .scrollDisabled(!isScrollable)
        .scrollDismissesKeyboard(.interactively)
        .frame(height: resolvedHeight, alignment: .top)
    }
}

/// Calm collapsible Session Plan Shelf docked above the composer (matching Desktop `ComposerPlanShelf`).
struct SessionPlanShelfView: View {
    @ObservedObject var store: OrbitIosStore
    let viewportCap: CGFloat
    @ObservedObject private var stageState: OrbitStageStreamState
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var shelfHeaderHeight: CGFloat = OrbitSpacing.hitTarget

    init(store: OrbitIosStore, viewportCap: CGFloat) {
        self._store = ObservedObject(wrappedValue: store)
        self.viewportCap = viewportCap
        self._stageState = ObservedObject(wrappedValue: store.stageState)
    }

    private var planSteps: [SessionPlanStepView] {
        stageState.agentStage?.insights.planSteps ?? []
    }

    @MainActor
    static func hasContent(store: OrbitIosStore) -> Bool {
        store.activePlanShelfEvaluation().visible
    }

    var body: some View {
        let steps = planSteps
        let eval = store.activePlanShelfEvaluation()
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
            .onChange(of: eval.versionKey) { _ in
                store.markActivePlanObservedLiveIfNeeded()
            }
            .onChange(of: store.isActiveAgentTurnBusy) { busy in
                store.markActivePlanObservedLiveIfNeeded()
                if !busy {
                    withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                        isExpanded = false
                    }
                }
            }
            .onChange(of: eval.allSettled) { settled in
                if settled {
                    withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                        isExpanded = false
                    }
                }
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
