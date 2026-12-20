import AppKit
import Carbon.HIToolbox
import Foundation
import os
import SwiftUI

// MARK: - Physical Virtual KeyCode -> Base Key Resolver (Prevents Option `⌥` Dead-Key / Layout Corruption)

enum OrbitSettingsKeyCodeResolver {
    /// Maps macOS Carbon virtual keyCodes (`kVK_ANSI_*` and navigation/function keys) directly to
    /// canonical ASCII base keys so Option (`⌥`) chords like `⌘⌥E` or `⌃⌥S` record `"E"` / `"S"`
    /// cleanly instead of dead-key accents (`"´"`) or layout symbols (`"ß"`).
    static func physicalBaseKey(forKeyCode keyCode: UInt16) -> String? {
        switch Int(keyCode) {
        // Letters A–Z
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"

        // Top-row & Keypad Digits 0–9
        case kVK_ANSI_0, kVK_ANSI_Keypad0: return "0"
        case kVK_ANSI_1, kVK_ANSI_Keypad1: return "1"
        case kVK_ANSI_2, kVK_ANSI_Keypad2: return "2"
        case kVK_ANSI_3, kVK_ANSI_Keypad3: return "3"
        case kVK_ANSI_4, kVK_ANSI_Keypad4: return "4"
        case kVK_ANSI_5, kVK_ANSI_Keypad5: return "5"
        case kVK_ANSI_6, kVK_ANSI_Keypad6: return "6"
        case kVK_ANSI_7, kVK_ANSI_Keypad7: return "7"
        case kVK_ANSI_8, kVK_ANSI_Keypad8: return "8"
        case kVK_ANSI_9, kVK_ANSI_Keypad9: return "9"

        // Punctuation
        case kVK_ANSI_Equal, kVK_ANSI_KeypadEquals: return "="
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: return "-"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period, kVK_ANSI_KeypadDecimal: return "."
        case kVK_ANSI_Slash, kVK_ANSI_KeypadDivide: return "/"
        case kVK_ANSI_Grave: return "`"
        case kVK_ANSI_KeypadPlus: return "+"
        case kVK_ANSI_KeypadMultiply: return "*"

        // Navigation, Whitespace & Editing
        case kVK_Return, kVK_ANSI_KeypadEnter: return "Enter"
        case kVK_Tab: return "Tab"
        case kVK_Space: return "Space"
        case kVK_Delete: return "Backspace"
        case kVK_ForwardDelete: return "Delete"
        case kVK_Home: return "Home"
        case kVK_End: return "End"
        case kVK_PageUp: return "PageUp"
        case kVK_PageDown: return "PageDown"
        case kVK_LeftArrow: return "ArrowLeft"
        case kVK_RightArrow: return "ArrowRight"
        case kVK_DownArrow: return "ArrowDown"
        case kVK_UpArrow: return "ArrowUp"

        // Function Keys F1–F12
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"

        default:
            return nil
        }
    }
}

// MARK: - 3. Shortcuts Settings (Global Hotkey + Interactive 26-Action Keybinding Recorder)

private final class OrbitShortcutMonitorTokenBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Any?>(initialState: nil)

    private struct SendableMonitorToken: @unchecked Sendable {
        let token: Any
    }

    func replace(with monitor: Any?) {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = monitor
            return old
        }
        Self.removeMonitorIfNeeded(previous)
    }

    func invalidate() {
        replace(with: nil)
    }

    deinit {
        invalidate()
    }

    private static func removeMonitorIfNeeded(_ monitor: Any?) {
        guard let monitor else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(monitor)
        } else {
            let boxed = SendableMonitorToken(token: monitor)
            DispatchQueue.main.async {
                NSEvent.removeMonitor(boxed.token)
            }
        }
    }
}

@MainActor
final class OrbitShortcutRecorderMonitor {
    private let tokenBox = OrbitShortcutMonitorTokenBox()
    private weak var boundStore: OrbitMacAppStore?

    func start(store: OrbitMacAppStore, onKeyDown: @escaping @MainActor (NSEvent) -> NSEvent?) {
        stop()
        boundStore = store
        store.shortcuts.isRecordingShortcut = true
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let eventWindow = event.window,
                  (eventWindow is OrbitMacSettingsSheetWindow
                    || eventWindow.windowController is OrbitMacSettingsWindowController
                    || eventWindow.sheetParent is OrbitMacSettingsSheetWindow) else {
                return event
            }
            return onKeyDown(event)
        }
        tokenBox.replace(with: monitor)
    }

    func stop() {
        tokenBox.invalidate()
        boundStore?.shortcuts.isRecordingShortcut = false
        boundStore = nil
    }

    deinit {
        tokenBox.invalidate()
    }
}

struct OrbitMacSettingsShortcutsView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hotkeyController: OrbitMacGlobalHotkeyController
    let highlightedSettingId: String?
    var jumpNonce: UInt64 = 0
    let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var shortcutFilter: String = ""
    @State private var recordingActionId: OrbitShortcutActionId? = nil
    @State private var recorderFeedback: String? = nil
    @State private var pendingConflict: (actionId: OrbitShortcutActionId, chord: OrbitKeyChord, conflict: OrbitShortcutActionDefinition)? = nil
    @State private var recorderMonitor = OrbitShortcutRecorderMonitor()

    private var customCount: Int {
        store.shortcuts.customBindings.count
    }

    var body: some View {
        let _ = l10n.revision
        let _ = store.shortcuts.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                Section(OrbitL10n.tr("Global Quick Dispatch Hotkey")) {
                    Picker(OrbitL10n.tr("Global Shortcut"), selection: $preferences.globalHotkeyPreset) {
                        ForEach(OrbitGlobalHotkeyPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .onChange(of: preferences.globalHotkeyPreset) { _, next in
                        onHotkeyPresetChanged(next)
                    }

                    LabeledContent(OrbitL10n.tr("Registration Status"), value: hotkeyController.status.summaryText)
                }

                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(palette.fgMuted)
                            .font(.system(size: 12))
                        TextField(OrbitL10n.tr("Filter 26 actions or key chords…"), text: $shortcutFilter)
                            .textFieldStyle(.plain)
                        if !shortcutFilter.isEmpty {
                            Button {
                                shortcutFilter = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        Divider().frame(height: 14)
                        Button(OrbitL10n.tr("Reset All Defaults")) {
                            stopRecording()
                            store.shortcuts.resetAll()
                            store.persistCustomKeybindings()
                            store.showToast(OrbitL10n.tr("Reset all shortcuts to defaults"), style: .info)
                        }
                        .controlSize(.small)
                        .disabled(customCount == 0)
                    }
                    .orbitSettingsScrollAnchor("settings.searchShortcutsPlaceholder", highlightedId: highlightedSettingId)

                    if let feedback = recorderFeedback {
                        OrbitSettingsFeedbackBanner(message: feedback, tone: .warning) {
                            recorderFeedback = nil
                        }
                    }

                    if let conflictState = pendingConflict {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundStyle(palette.warning)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(
                                    OrbitL10n.fmt(
                                        "%@ is already assigned to %@",
                                        conflictState.chord.macDisplayString,
                                        Self.localizedActionLabel(conflictState.conflict.id)
                                    )
                                )
                                .font(.system(size: 12, weight: .medium))
                                Text(OrbitL10n.tr("Swap chords between the two actions?"))
                                    .font(.caption)
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Spacer()
                            Button(OrbitL10n.tr("Cancel")) {
                                pendingConflict = nil
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Swap")) {
                                store.shortcuts.swapOrAssign(conflictState.chord, for: conflictState.actionId)
                                store.persistCustomKeybindings()
                                pendingConflict = nil
                                recorderFeedback = nil
                                store.showToast(OrbitL10n.tr("Swapped keyboard shortcuts"), style: .success)
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(8)
                        .background(palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                } header: {
                    HStack {
                        Text(OrbitL10n.tr("Interactive Keybindings (26 Actions)"))
                        if customCount > 0 {
                            OrbitSettingsStatusBadge(text: "\(customCount) \(OrbitL10n.tr("Custom"))", tone: .info)
                        }
                    }
                }

                let contextualRows = filteredContextualComposerShortcuts()
                if !contextualRows.isEmpty {
                    Section(OrbitL10n.tr("Composer Send Shortcuts")) {
                        ForEach(contextualRows, id: \.id) { row in
                            HStack(spacing: 10) {
                                Text(row.label)
                                    .fontWeight(.medium)
                                Spacer()
                                Text(row.keys)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                                    )
                            }
                        }
                    }
                }

                ForEach(OrbitShortcutScope.allCases, id: \.self) { scope in
                    let actions = filteredActions(for: scope)
                    if !actions.isEmpty {
                        Section(Self.scopeTitle(scope)) {
                            ForEach(actions) { def in
                                shortcutRow(def)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .onChange(of: store.shortcuts.isRecordingShortcut) { _, isRecording in
            if !isRecording && recordingActionId != nil {
                stopRecording()
            }
        }
        .onChange(of: isSettingsVisible) { _, visible in
            if !visible {
                stopRecording()
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private struct ContextualShortcutRow: Identifiable {
        let id: String
        let label: String
        let keys: String
    }

    private func filteredContextualComposerShortcuts() -> [ContextualShortcutRow] {
        let isSteer = store.composer.deliveryMode == .steer
        let primaryKeys = preferences.sendOnEnter ? "↵" : "⌘↵"
        let newlineKeys = preferences.sendOnEnter ? "⇧↵" : "↵"
        let altKeys = OrbitMacComposerLogic.alternateSendShortcutLabel(sendOnEnter: preferences.sendOnEnter)
        let rows: [ContextualShortcutRow] = [
            ContextualShortcutRow(
                id: "primary-send",
                label: isSteer
                    ? OrbitL10n.tr("Send or Steer Running Agent")
                    : OrbitL10n.tr("Send or Queue Prompt"),
                keys: primaryKeys
            ),
            ContextualShortcutRow(
                id: "newline",
                label: OrbitL10n.tr("Insert New Line"),
                keys: newlineKeys
            ),
            ContextualShortcutRow(
                id: "alt-send",
                label: isSteer
                    ? OrbitL10n.tr("Queue Follow-Up While Running")
                    : OrbitL10n.tr("Steer Running Agent"),
                keys: altKeys
            ),
            ContextualShortcutRow(
                id: "stop-generation",
                label: OrbitL10n.tr("Stop Generation"),
                keys: "Esc Esc"
            ),
        ]
        let q = shortcutFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return rows }
        return rows.filter {
            $0.label.lowercased().contains(q) || $0.keys.lowercased().contains(q)
        }
    }

    private func filteredActions(for scope: OrbitShortcutScope) -> [OrbitShortcutActionDefinition] {
        let q = shortcutFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return OrbitShortcutRegistryLogic.actions.filter { def in
            guard def.scope == scope else { return false }
            guard !q.isEmpty else { return true }
            let label = Self.localizedActionLabel(def.id).lowercased()
            let chord = store.shortcuts.effectiveChord(for: def.id)
            return label.contains(q)
                || def.id.rawValue.lowercased().contains(q)
                || chord.canonicalString.lowercased().contains(q)
                || chord.macDisplayString.lowercased().contains(q)
        }
    }

    private func isAltChordReassigned(_ altChord: OrbitKeyChord, excluding actionId: OrbitShortcutActionId) -> Bool {
        let target = altChord.canonicalString
        return OrbitShortcutRegistryLogic.actions.contains { other in
            other.id != actionId && store.shortcuts.effectiveChord(for: other.id).canonicalString == target
        }
    }

    private func shortcutRow(_ def: OrbitShortcutActionDefinition) -> some View {
        let isRecording = recordingActionId == def.id
        let effective = store.shortcuts.effectiveChord(for: def.id)
        let isCustom = store.shortcuts.customBindings[def.id.rawValue] != nil

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.localizedActionLabel(def.id))
                        .fontWeight(.medium)
                    if isCustom {
                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Custom"), tone: .info)
                    }
                }
                if let alt = def.altDefaultChord,
                   !isCustom,
                   !isAltChordReassigned(alt, excluding: def.id) {
                    Text("\(OrbitL10n.tr("Also")): \(alt.macDisplayString)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
            }

            Spacer()

            if isRecording {
                Button {
                    stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 6, height: 6)
                        Text(OrbitL10n.tr("Press shortcut… (Esc to cancel)"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(palette.accentSky.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.accentSky, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    startRecording(for: def.id)
                } label: {
                    Text(effective.macDisplayString)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Click to record a new keyboard shortcut"))
            }

            if isCustom {
                Button {
                    store.shortcuts.setCustomChord(nil, for: def.id)
                    store.persistCustomKeybindings()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .help(OrbitL10n.fmt("Reset to default (%@)", def.defaultChord.macDisplayString))
            }
        }
        .orbitSettingsScrollAnchor(def.labelKey, highlightedId: highlightedSettingId)
    }

    // MARK: AppKit NSEvent Keybinding Recorder

    private func startRecording(for actionId: OrbitShortcutActionId) {
        stopRecording()
        recordingActionId = actionId
        recorderFeedback = nil
        pendingConflict = nil

        recorderMonitor.start(store: store) { event in
            guard let targetAction = recordingActionId else { return event }

            let cleanMods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if Int(event.keyCode) == kVK_Escape && cleanMods.isEmpty {
                stopRecording()
                return nil
            }

            if Int(event.keyCode) == kVK_Escape {
                recorderFeedback = OrbitL10n.tr("Escape cannot be assigned to a keyboard shortcut.")
                return nil
            }

            guard let chord = Self.chord(from: event) else {
                recorderFeedback = OrbitL10n.tr("Include ⌘, ⌃, ⌥, or use a function key (F1–F12).")
                return nil
            }

            if OrbitShortcutRegistryLogic.isOsReservedChord(chord, isMac: true) {
                recorderFeedback = OrbitL10n.fmt(
                    "%@ is reserved by macOS and cannot be reassigned.",
                    chord.macDisplayString
                )
                return nil
            }

            let conflicts = OrbitShortcutRegistryLogic.findConflicts(
                for: targetAction,
                candidateChord: chord.canonicalString,
                customKeybindings: store.shortcuts.customBindings,
                isMac: true
            )
            stopRecording()
            if let firstConflict = conflicts.first {
                pendingConflict = (actionId: targetAction, chord: chord, conflict: firstConflict)
            } else {
                store.shortcuts.setCustomChord(chord, for: targetAction)
                store.persistCustomKeybindings()
                store.showToast(
                    OrbitL10n.fmt("Bound %@ to %@", Self.localizedActionLabel(targetAction), chord.macDisplayString),
                    style: .success
                )
            }
            return nil
        }
    }

    private func stopRecording() {
        recorderMonitor.stop()
        recordingActionId = nil
        store.shortcuts.isRecordingShortcut = false
    }

    static func chord(from event: NSEvent) -> OrbitKeyChord? {
        if Int(event.keyCode) == kVK_Escape {
            return nil
        }

        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        var mods: OrbitKeyModifiers = []
        if flags.contains(.command) { mods.insert(.mod) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }

        let rawKey: String
        if let physical = OrbitSettingsKeyCodeResolver.physicalBaseKey(forKeyCode: event.keyCode) {
            rawKey = physical
        } else if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            rawKey = chars
        } else {
            return nil
        }

        guard let base = OrbitShortcutRegistryLogic.normalizeBaseKey(rawKey),
              base != "Escape" else {
            return nil
        }
        let isFunctionKey = base.hasPrefix("F") && Int(base.dropFirst()).map({ (1...12).contains($0) }) == true
        guard mods.contains(.mod)
            || mods.contains(.control)
            || mods.contains(.option)
            || isFunctionKey
            || (mods == [.shift] && base == "Tab") else {
            return nil
        }
        return OrbitKeyChord(key: base, modifiers: mods)
    }

    private static func scopeTitle(_ scope: OrbitShortcutScope) -> String {
        switch scope {
        case .global: return OrbitL10n.tr("Global & Navigation")
        case .stage: return OrbitL10n.tr("Conversation Stage")
        case .panels: return OrbitL10n.tr("Panels & Workbench")
        case .composer: return OrbitL10n.tr("Composer")
        case .approvals: return OrbitL10n.tr("Approvals")
        }
    }

    private static func localizedActionLabel(_ id: OrbitShortcutActionId) -> String {
        switch id {
        case .commandPalette: return OrbitL10n.tr("Command Palette")
        case .openWorkspaceDirectory: return OrbitL10n.tr("Workspace Directory")
        case .prevWorkspaceSession: return OrbitL10n.tr("Previous Session in Workspace")
        case .nextWorkspaceSession: return OrbitL10n.tr("Next Session in Workspace")
        case .find: return OrbitL10n.tr("Find in Conversation")
        case .sidebarFilter: return OrbitL10n.tr("Filter Sidebar Conversations")
        case .openSettings: return OrbitL10n.tr("Open Settings")
        case .newConversation: return OrbitL10n.tr("New Conversation")
        case .openGlobalOverview: return OrbitL10n.tr("Open Personal Agent")
        case .nextAttention: return OrbitL10n.tr("Next Pending Approval")
        case .toggleSidebar: return OrbitL10n.tr("Toggle Left Sidebar")
        case .toggleSidePanel: return OrbitL10n.tr("Toggle Right Workbench")
        case .newSideTab: return OrbitL10n.tr("New Side Panel Tab")
        case .reopenClosedSideTab: return OrbitL10n.tr("Reopen Closed Tab")
        case .toggleOverviewHud: return OrbitL10n.tr("Toggle Stage Overview HUD")
        case .quickOpenFile: return OrbitL10n.tr("Quick Open File")
        case .toggleDiff: return OrbitL10n.tr("Toggle Diff Review")
        case .toggleTerminal: return OrbitL10n.tr("Toggle Terminal")
        case .toggleSideQuestion: return OrbitL10n.tr("Side Question (/btw)")
        case .openExternalEditor: return OrbitL10n.tr("Open in External Editor")
        case .cycleMode: return OrbitL10n.tr("Cycle Permission Mode")
        case .approveAllow: return OrbitL10n.tr("Approve Request")
        case .approveAlways: return OrbitL10n.tr("Always Allow in Session")
        case .approveDeny: return OrbitL10n.tr("Deny Request")
        case .approvalPrev: return OrbitL10n.tr("Previous Pending Approval")
        case .approvalNext: return OrbitL10n.tr("Next Pending Approval in Queue")
        }
    }
}
