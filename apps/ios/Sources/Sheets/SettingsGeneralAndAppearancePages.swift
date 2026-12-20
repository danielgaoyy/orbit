import SwiftUI

// MARK: - Group 1: Preferences Subpages (General & Appearance)

struct OrbitSettingsGeneralPage: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject var composerState: OrbitComposerState
    let focusKey: String?

    private static let defaultSendBehaviorDefaultsKey = "orbit.ios.defaultSendBehavior"

    @Environment(\.orbitPalette) private var palette
    @AppStorage(OrbitSettingsGeneralPage.defaultSendBehaviorDefaultsKey) private var savedSendBehaviorRaw: String = OrbitComposerDeliveryBehavior.queue.rawValue

    private let permissionModes: [(mode: FfiSessionMode, title: String, subtitle: String)] = [
        (.default, "Always Ask", "Prompt before edits, commands, and external tools"),
        (.auto, "Auto (Guardian)", "Auto-approve safe actions using your Guardian policy"),
        (.acceptEdits, "Accept Edits", "Auto-accept workspace file edits, prompt on shell commands"),
        (.fullAccess, "Full Access", "Execute edits and commands without prompts")
    ]

    private let languages: [(code: String, label: String)] = [
        ("", "System"),
        ("en", "English"),
        ("zh-Hans", "简体中文"),
        ("ja", "日本語")
    ]

    private var activeDeliveryBehavior: OrbitComposerDeliveryBehavior {
        OrbitComposerDeliveryBehavior.fromStorage(savedSendBehaviorRaw)
    }

    private var appVersionLabel: String {
        let short = store.appShortVersion
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
    }

    var body: some View {
        let currentPermissionMode = OrbitIosStore.sessionModeFromRaw(store.defaultPermissionModeRaw)
        List {
            // 1. Default Permission Mode (EXCLUSIVELY here — H-55)
            Section {
                ForEach(Array(permissionModes.enumerated()), id: \.offset) { _, item in
                    let selected = currentPermissionMode == item.mode
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.setDefaultPermissionMode(item.mode)
                    } label: {
                        HStack(spacing: OrbitSpacing.md) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr(item.title))
                                    .font(OrbitTypography.subhead(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                                Text(OrbitL10n.tr(item.subtitle))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.primary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .listRowInsets(rowInsets)
                    .listRowBackground(
                        OrbitSettingsListFocusBackground(key: "default_mode", activeFocusKey: focusKey)
                    )
                    .listRowSeparatorTint(palette.hairline)
                }
            } header: {
                sectionHeader(OrbitL10n.tr("Default Permission Mode"))
            }

            // 2. Default Send Behavior While Running
            Section {
                sendBehaviorRow(
                    behavior: .queue,
                    title: OrbitL10n.tr("Queue"),
                    subtitle: OrbitL10n.tr("Deliver after the current turn completes")
                )
                sendBehaviorRow(
                    behavior: .steer,
                    title: OrbitL10n.tr("Steer"),
                    subtitle: OrbitL10n.tr("Inject guidance mid-turn where supported")
                )
                Toggle(isOn: Binding(
                    get: { store.composerState.enterToSend },
                    set: { enabled in
                        OrbitHaptics.trigger(.selection)
                        store.composerState.setEnterToSend(enabled)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Return Key Sends Message"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Use the keyboard's bottom-right key to send prompts"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .tint(palette.direct)
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "send_behavior", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("Default Send Behavior While Running"))
            }

            // 3. Language
            Section {
                ForEach(languages, id: \.code) { lang in
                    let isSelected = store.preferredLanguageCode == lang.code
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.setPreferredLanguage(lang.code)
                    } label: {
                        HStack {
                            Text(lang.code.isEmpty ? OrbitL10n.tr(lang.label) : lang.label)
                                .font(OrbitTypography.subhead(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? palette.primary : palette.fgPrimary)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.primary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .listRowInsets(rowInsets)
                    .listRowBackground(
                        OrbitSettingsListFocusBackground(key: "language", activeFocusKey: focusKey)
                    )
                    .listRowSeparatorTint(palette.hairline)
                }
            } header: {
                sectionHeader(OrbitL10n.tr("Language"))
            }

            // 4. Workspace & Reading
            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Default Execution Mode"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(store.draftUseWorktree ? OrbitL10n.tr("Isolated Git Worktree") : OrbitL10n.tr("Direct Local Folder"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker(
                        OrbitL10n.tr("Default Execution Mode"),
                        selection: Binding(
                            get: { store.draftUseWorktree },
                            set: { nextVal in
                                OrbitHaptics.trigger(.selection)
                                store.setDraftUseWorktree(nextVal)
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("Local")).tag(false)
                        Text(OrbitL10n.tr("Worktree")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Step display"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Control how thinking and tool step groups expand during runs. Earlier folded steps and item details always stay collapsed."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker(
                        OrbitL10n.tr("Step display"),
                        selection: Binding(
                            get: { store.stepDisplayMode },
                            set: { nextMode in
                                guard nextMode != store.stepDisplayMode else { return }
                                OrbitHaptics.trigger(.selection)
                                store.setStepDisplayMode(nextMode.ffiValue)
                            }
                        )
                    ) {
                        ForEach(OrbitStepDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "step_display", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("Workspace & Reading"))
            }

            // 5. About
            Section {
                LabeledContent {
                    Text(appVersionLabel)
                        .font(OrbitTypography.code(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                } label: {
                    Text(OrbitL10n.tr("Version"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                }
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                LabeledContent {
                    Text("Noise NK · E2EE")
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                } label: {
                    Text(OrbitL10n.tr("Encryption"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                }
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("About"))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .navigationTitle(OrbitL10n.tr("General"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let currentRaw = store.composerState.deliveryBehavior.rawValue
            if savedSendBehaviorRaw != currentRaw {
                savedSendBehaviorRaw = currentRaw
            }
        }
        .onChange(of: savedSendBehaviorRaw) { _, newRaw in
            let parsed = OrbitComposerDeliveryBehavior.fromStorage(newRaw)
            if store.composerState.deliveryBehavior != parsed {
                store.composerState.deliveryBehavior = parsed
            }
        }
        .onChange(of: store.composerState.deliveryBehavior) { _, newBehavior in
            if savedSendBehaviorRaw != newBehavior.rawValue {
                savedSendBehaviorRaw = newBehavior.rawValue
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
    }

    private func sendBehaviorRow(
        behavior: OrbitComposerDeliveryBehavior,
        title: String,
        subtitle: String
    ) -> some View {
        let selected = activeDeliveryBehavior == behavior
        return Button {
            OrbitHaptics.trigger(.selection)
            savedSendBehaviorRaw = behavior.rawValue
            store.setDefaultSendBehavior(behavior)
        } label: {
            HStack(spacing: OrbitSpacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .listRowInsets(rowInsets)
        .listRowBackground(
            OrbitSettingsListFocusBackground(key: "send_behavior", activeFocusKey: focusKey)
        )
        .listRowSeparatorTint(palette.hairline)
    }
}

struct OrbitSettingsAppearancePage: View {
    @ObservedObject var store: OrbitIosStore
    @Binding var appearanceRaw: String
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedMode: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    var body: some View {
        List {
            Section {
                Picker(
                    OrbitL10n.tr("Theme"),
                    selection: Binding(
                        get: { selectedMode },
                        set: { mode in
                            guard mode != selectedMode else { return }
                            OrbitHaptics.trigger(.selection)
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                appearanceRaw = mode.rawValue
                            }
                            store.setAppearanceMode(mode.rawValue)
                        }
                    )
                ) {
                    ForEach(OrbitAppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "appearance", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                Text(OrbitL10n.tr("Theme"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
            } footer: {
                Text(OrbitL10n.tr("System automatically follows your iOS Light and Dark appearance."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .navigationTitle(OrbitL10n.tr("Appearance"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let normalized = OrbitAppearanceMode.fromStorage(appearanceRaw).rawValue
            if appearanceRaw != normalized {
                appearanceRaw = normalized
            }
        }
    }
}
