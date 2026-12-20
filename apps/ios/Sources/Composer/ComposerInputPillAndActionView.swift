import SwiftUI
import UIKit

// MARK: - Main Composer Pill, Action Slot & Model Trigger

extension OmniComposerView {
    var composerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if voiceController.isRecording {
                    OrbitVoiceRecordingStrip(controller: voiceController) {
                        store.hapticLight()
                        voiceController.stopRecording(discard: true)
                    }
                    .transition(.orbitDisclosure(reduceMotion: reduceMotion, fadeWhenReduced: true))
                }
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                value: voiceController.isRecording
            )

            if hasTrayItems {
                attachmentsTray
            }

            if let warning = attachmentSubmissionWarning {
                HStack(spacing: OrbitSpacing.xs) {
                    if store.hasFailedAttachments {
                        Image(systemName: "exclamationmark.circle")
                            .accessibilityHidden(true)
                    }
                    if !store.hasFailedAttachments || !pendingAttachmentImports.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    Text(warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(store.hasFailedAttachments ? palette.warning : palette.fgMuted)
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)
            }

            if let directive = composer.slashDirective {
                HStack(spacing: OrbitSpacing.xs) {
                    Button {
                        composer.slashDirective = nil
                        store.hapticLight()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: directive.icon)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.primary)
                                .accessibilityHidden(true)
                            Text("/\(directive.rawValue)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Clear /%@ directive", directive.rawValue))

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, hasTrayItems ? 0 : OrbitSpacing.xs)
            }

            // Auto-expanding 1..6 line native TextView
            ZStack(alignment: .topLeading) {
                if composer.text.isEmpty {
                    Text(placeholderText)
                        .font(
                            .system(
                                size: min(composerBodyPointSize, ComposerTextView.maxScaledBodyPointSize),
                                weight: .regular
                            )
                        )
                        .foregroundStyle(palette.fgMuted.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                ComposerTextView(
                    text: $composer.text,
                    cursorOffset: $cursorUtf16Offset,
                    draftScope: store.composerDraftScopeKey,
                    focusNonce: composer.focusNonce,
                    blurNonce: composer.blurNonce,
                    firstLineHeadIndent: 0,
                    textColor: UIColor(palette.fgPrimary),
                    tintColor: UIColor(palette.primary),
                    maxLines: isAutocompleteVisible ? 4 : 6,
                    customMaxHeight: verticalSizeClass == .compact ? 64 : nil,
                    cursorIsUtf16: true,
                    isAutocompleteActive: isAutocompleteVisible,
                    enterToSend: composer.enterToSend,
                    onBackspaceAtStart: {
                        guard composer.slashDirective != nil else { return false }
                        composer.slashDirective = nil
                        store.hapticLight()
                        return true
                    },
                    onFocusChanged: { focused in
                        composer.isFocused = focused
                        DispatchQueue.main.async {
                            if !composer.isFocused && !store.hasDemoComposerLaunch {
                                dismissedTriggerSignature = nil
                                clearAutocompleteState(clearMentionCache: true)
                            } else if !composer.text.isEmpty {
                                refreshAutocompleteCache()
                            }
                        }
                    },
                    onPasteImage: { image in
                        handleCapturedPhoto(image)
                    },
                    onLargeTextPaste: { pastedText in
                        let scope = currentDraftScope
                        let data = Data(pastedText.utf8)
                        store.attachFile(
                            filename: "pasted-snippet.txt",
                            mimeType: "text/plain",
                            data: data,
                            isImageHint: false,
                            expectedHostId: scope.hostId,
                            expectedDraftScopeKey: scope.draftScopeKey
                        )
                        store.showToast(OrbitL10n.tr("Attached large paste as snippet"))
                    },
                    onAutocompleteMoveUp: {
                        moveAutocompleteSelection(delta: -1)
                    },
                    onAutocompleteMoveDown: {
                        moveAutocompleteSelection(delta: 1)
                    },
                    onAutocompleteConfirm: {
                        confirmSelectedAutocomplete()
                    },
                    onAutocompleteDismiss: {
                        dismissAutocompletePanel()
                    },
                    onSubmit: {
                        handleKeyboardSubmit()
                    }
                )
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, (hasTrayItems || composer.slashDirective != nil) ? OrbitSpacing.xs : OrbitSpacing.md)
            .padding(.bottom, 2)

            // Bottom Control Bar — unified 32pt visual controls inside 44–48pt touch targets (H-22, H-27, H-31)
            HStack(alignment: .center, spacing: 0) {
                // [+] Native Attachment Menu (Photos / Camera / Files)
                if store.selectedHostId == nil && !store.hasDemoStageOverlay {
                    Button {
                        store.hapticLight()
                        store.presentSheetSafely(.qrPair)
                    } label: {
                        plusButtonLabel
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Pair a Host to Attach Photos or Files"))
                } else {
                    Menu {
                        Section(OrbitL10n.tr("Attach")) {
                            Button {
                                store.hapticLight()
                                photoPickerScope = currentDraftScope
                                isPhotosPickerPresented = true
                            } label: {
                                Label(OrbitL10n.tr("Photos"), systemImage: "photo.on.rectangle")
                            }

                            Button {
                                store.hapticLight()
                                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                                    cameraPickerScope = currentDraftScope
                                    isCameraPickerPresented = true
                                } else {
                                    store.showToast(OrbitL10n.tr("Camera is unavailable on this device"), isWarning: true)
                                }
                            } label: {
                                Label(OrbitL10n.tr("Camera"), systemImage: "camera")
                            }

                            Button {
                                store.hapticLight()
                                fileImporterScope = currentDraftScope
                                isFileImporterPresented = true
                            } label: {
                                Label(OrbitL10n.tr("Files"), systemImage: "folder")
                            }
                        }

                        if !store.isActiveAgentPersonalAgent {
                            Section(OrbitL10n.tr("Workspace Context")) {
                                Button {
                                    store.hapticLight()
                                    isExtraDirsSheetPresented = true
                                } label: {
                                    Label(
                                        store.activeExtraDirs.isEmpty
                                            ? OrbitL10n.tr("Extra Directories")
                                            : OrbitL10n.fmt("Extra Directories (%d)", store.activeExtraDirs.count),
                                        systemImage: "folder.badge.plus"
                                    )
                                }
                            }
                        }
                    } label: {
                        plusButtonLabel
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel(OrbitL10n.tr("Attach Photos, Camera, or Files"))
                }

                // [Agent Icon + Model + Effort ⌄] anchored native Popover (stationary, never jumps on busy)
                ComposerModelTriggerButton(
                    provider: store.selectedProvider,
                    modelDisplayName: store.composerModelDisplayName,
                    effortDisplayLabel: store.composerEffortDisplayLabel,
                    isPresented: $store.isModelPickerPresented,
                    onTap: {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil,
                            from: nil,
                            for: nil
                        )
                        composer.requestBlur()
                        store.hapticLight()
                        store.isModelPickerPresented.toggle()
                    },
                    popoverContent: {
                        ModelPickerPopoverView(store: store)
                            .environment(\.orbitPalette, palette)
                    }
                )
                .accessibilityIdentifier("orbit.composer.modelButton")

                Spacer(minLength: OrbitSpacing.xs)

                // [Fast Mode ⚡] toggle — strictly gated on `supportsFastMode` (hidden for Gemini/Antigravity, H-27)
                if !store.isActiveAgentPersonalAgent && store.currentComposerSupportsFastMode {
                    Button {
                        store.hapticLight()
                        store.setFastMode(!store.fastModeEnabled)
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(store.fastModeEnabled ? palette.warning : palette.fgSecondary)
                            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                            .background(
                                store.fastModeEnabled ? palette.warning.opacity(0.14) : Color.clear,
                                in: Circle()
                            )
                            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(store.fastModeEnabled ? OrbitL10n.tr("Fast mode on") : OrbitL10n.tr("Fast mode off"))
                    .accessibilityAddTraits(store.fastModeEnabled ? .isSelected : [])
                }

                // Native Access Permissions Menu (Parity-7; Context occupancy lives in header ••• Menu)
                if !store.isActiveAgentPersonalAgent {
                    Menu {
                        Section(OrbitL10n.tr("Access Permissions")) {
                            permissionMenuOption(
                                mode: .default,
                                title: OrbitL10n.tr("Always Ask"),
                                subtitle: OrbitL10n.tr("Require approval before file edits and commands"),
                                systemImage: "shield"
                            )
                            permissionMenuOption(
                                mode: .auto,
                                title: OrbitL10n.tr("Auto (Guardian)"),
                                subtitle: OrbitL10n.tr("Auto-approve safe actions using your Guardian policy"),
                                systemImage: "checkmark.shield.fill"
                            )
                            permissionMenuOption(
                                mode: .acceptEdits,
                                title: OrbitL10n.tr("Accept Edits"),
                                subtitle: OrbitL10n.tr("Auto-approve file edits, ask before commands"),
                                systemImage: "checkmark.shield"
                            )
                            permissionMenuOption(
                                mode: .plan,
                                title: OrbitL10n.tr("Plan Mode"),
                                subtitle: OrbitL10n.tr("Draft and review a plan before making edits"),
                                systemImage: "list.bullet.clipboard"
                            )
                            permissionMenuOption(
                                mode: .fullAccess,
                                title: OrbitL10n.tr("Full Access"),
                                subtitle: OrbitL10n.tr("Edit files and run commands without prompts"),
                                systemImage: "shield.slash"
                            )
                        }
                    } label: {
                        Image(systemName: OrbitFormatters.sessionModeIcon(normalizedPermissionMode))
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(
                                normalizedPermissionMode == .fullAccess ? palette.warning : palette.fgSecondary
                            )
                            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel(
                        OrbitL10n.fmt("Access Permissions: %@", OrbitFormatters.sessionModeLabel(normalizedPermissionMode))
                    )
                }

                // Single-Slot Stationary Circular Right Action (H-22):
                // Strictly ONE 32x32pt circle inside a 48x48pt touch target.
                singleSlotRightActionButton
            }
            .padding(.leading, 4)
            .padding(.trailing, 2)
            .padding(.bottom, 2)
        }
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit.composer.card")
    }

    // MARK: - Single-Slot Right Action Circle + 300ms Long-Press Delivery & Stop Menu (H-22)

    @ViewBuilder
    var singleSlotRightActionButton: some View {
        switch rightAction {
        case .voiceStop:
            Button {
                store.hapticMedium()
                voiceController.stopRecording(discard: false)
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.danger)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 10, height: 10)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Stop Recording"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .stop:
            Button {
                store.interruptActiveAgent()
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.subtleFill)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(palette.danger)
                        .frame(width: 11, height: 11)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Stop Generation"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .sendBusy:
            let behavior = effectiveBusyDeliveryBehavior
            let isSteer = behavior == .steer
            let awaitingDecision = store.isActiveAgentAwaitingDecision
            let label = isSteer ? OrbitL10n.tr("Steer Active Turn") : OrbitL10n.tr("Queue Prompt")
            let deliverySectionHeader: String = {
                if let warning = attachmentSubmissionWarning {
                    return warning
                }
                if awaitingDecision {
                    return OrbitL10n.tr("Pending approval — follow-ups queue safely")
                }
                return OrbitL10n.tr("Delivery Mode")
            }()
            Menu {
                Section(deliverySectionHeader) {
                    Toggle(
                        isOn: Binding(
                            get: { behavior == .queue },
                            set: { _ in selectDeliveryBehavior(.queue) }
                        )
                    ) {
                        Text(OrbitL10n.tr("Queue"))
                        Text(OrbitL10n.tr("Send automatically after current turn finishes"))
                        Image(systemName: "arrow.up.to.line")
                    }
                    .disabled(!canSubmitAttachments)

                    if !awaitingDecision {
                        Toggle(
                            isOn: Binding(
                                get: { behavior == .steer },
                                set: { _ in selectDeliveryBehavior(.steer) }
                            )
                        ) {
                            Text(OrbitL10n.tr("Steer"))
                            Text(OrbitL10n.tr("Guide the active run without interrupting"))
                            Image(systemName: "arrow.right")
                        }
                        .disabled(!canSubmitAttachments)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        store.interruptActiveAgent()
                    } label: {
                        Text(OrbitL10n.tr("Stop generation"))
                        Text(OrbitL10n.tr("Stop the active run and keep your draft"))
                        Image(systemName: "stop.circle")
                    }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.primary)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isSteer ? palette.accentSky : Color.clear,
                                    lineWidth: isSteer ? 2 : 0
                                )
                        )

                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)

                    if isSteer {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.elevated, lineWidth: 2)
                            )
                            .offset(x: 11, y: -11)
                    }
                }
                .opacity(canSubmitAttachments ? 1 : 0.45)
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            } primaryAction: {
                submitBusyDraft(behavior)
            }
            .menuOrder(.fixed)
            .accessibilityLabel(label)
            .accessibilityHint(attachmentSubmissionWarning ?? OrbitL10n.tr("Hold to choose Queue, Steer, or Stop"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .sendIdle:
            Button {
                guard checkAttachmentSubmission() else { return }
                store.submitComposer()
                composer.clearSqliteDraftNow(store: store)
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.primary)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(canSubmitAttachments ? 1 : 0.45)
            .accessibilityLabel(OrbitL10n.tr("Send Prompt"))
            .accessibilityHint(attachmentSubmissionWarning ?? "")
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .voiceIdle:
            let requiresHostPairing = store.selectedHostId == nil && !store.hasDemoStageOverlay && !store.isDemoChatMode
            Button {
                if requiresHostPairing {
                    store.presentSheetSafely(.qrPair)
                } else {
                    composer.requestBlur()
                    store.hapticLight()
                    let scope = currentDraftScope
                    voiceController.toggleRecording(
                        currentDraft: composer.text,
                        draftScopeKey: scope.draftScopeKey,
                        currentScopeKey: { [weak store = store] in store?.composerDraftScopeKey },
                        onTranscriptChanged: { updated in
                            guard currentDraftScope == scope else { return }
                            composer.text = updated
                        },
                        onPermissionDenied: { msg in
                            guard currentDraftScope == scope else { return }
                            store.showToast(msg, isWarning: true)
                        }
                    )
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.subtleFill)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    Image(systemName: "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                requiresHostPairing
                    ? OrbitL10n.tr("Pair a Host for Voice Input")
                    : OrbitL10n.tr("Voice Input")
            )
            .accessibilityIdentifier("orbit.composer.primaryAction")
        }
    }

    func permissionMenuOption(
        mode: FfiSessionMode,
        title: String,
        subtitle: String,
        systemImage: String
    ) -> some View {
        Toggle(
            isOn: Binding(
                get: { normalizedPermissionMode == mode },
                set: { _ in
                    store.hapticLight()
                    store.applySessionMode(mode)
                }
            )
        ) {
            Text(title)
            Text(subtitle)
            Image(systemName: systemImage)
        }
    }

    func submitBusyDraft(_ behavior: OrbitComposerDeliveryBehavior) {
        guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    func handleKeyboardSubmit() {
        switch rightAction {
        case .sendBusy:
            submitBusyDraft(effectiveBusyDeliveryBehavior)
        case .sendIdle:
            guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
            store.submitComposer()
            composer.clearSqliteDraftNow(store: store)
        case .voiceStop, .stop, .voiceIdle:
            break
        }
    }

    func selectDeliveryBehavior(_ behavior: OrbitComposerDeliveryBehavior) {
        guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
        store.setDefaultSendBehavior(behavior)
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    var plusButtonLabel: some View {
        Image(systemName: "plus")
            .font(OrbitTypography.icon)
            .foregroundStyle(palette.fgSecondary)
            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
            .contentShape(Rectangle())
    }
}

struct ComposerModelTriggerLabel: View, Equatable {
    let provider: FfiProviderKind
    let modelDisplayName: String
    let effortDisplayLabel: String?
    let palette: OrbitPalette

    @ScaledMetric(relativeTo: .subheadline) private var labelPointSize: CGFloat = 14

    static func == (lhs: ComposerModelTriggerLabel, rhs: ComposerModelTriggerLabel) -> Bool {
        lhs.provider == rhs.provider
            && lhs.modelDisplayName == rhs.modelDisplayName
            && lhs.effortDisplayLabel == rhs.effortDisplayLabel
            && lhs.palette == rhs.palette
    }

    var body: some View {
        let fontSize = min(labelPointSize, 18)
        HStack(spacing: 6) {
            OrbitProviderIcon(provider: provider, size: 16)

            Text(modelDisplayName)
                .font(.system(size: fontSize, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.tail)

            if let effortDisplayLabel {
                Text(effortDisplayLabel)
                    .font(.system(size: fontSize, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
        }
        .padding(.leading, 2)
        .padding(.trailing, OrbitSpacing.sm)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .contentShape(Rectangle())
    }
}

struct ComposerModelTriggerButton<PopoverContent: View>: View {
    let provider: FfiProviderKind
    let modelDisplayName: String
    let effortDisplayLabel: String?
    @Binding var isPresented: Bool
    let onTap: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @Environment(\.orbitPalette) private var palette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var accessibilitySelectionValue: String {
        var parts = [OrbitFormatters.providerLabel(provider), modelDisplayName]
        if let effortDisplayLabel, !effortDisplayLabel.isEmpty {
            parts.append(effortDisplayLabel)
        }
        return parts.joined(separator: ", ")
    }

    private var isCompactSheetPresentation: Bool {
        horizontalSizeClass == .compact
    }

    var body: some View {
        let popoverPresented = Binding<Bool>(
            get: { isPresented && !isCompactSheetPresentation },
            set: { next in
                if !isCompactSheetPresentation { isPresented = next }
            }
        )
        let sheetPresented = Binding<Bool>(
            get: { isPresented && isCompactSheetPresentation },
            set: { next in
                if isCompactSheetPresentation { isPresented = next }
            }
        )

        Button(action: onTap) {
            ComposerModelTriggerLabel(
                provider: provider,
                modelDisplayName: modelDisplayName,
                effortDisplayLabel: effortDisplayLabel,
                palette: palette
            )
            .equatable()
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel(OrbitL10n.tr("Select Provider, Model, and Reasoning Effort"))
        .accessibilityValue(accessibilitySelectionValue)
        .popover(
            isPresented: popoverPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            popoverContent()
        }
        .sheet(isPresented: sheetPresented) {
            popoverContent()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(palette.canvas)
                .environment(\.orbitPalette, palette)
        }
    }
}
