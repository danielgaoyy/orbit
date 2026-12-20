import CoreGraphics
import Foundation

// MARK: - Pure Testable Composer Logic (Auto-Grow, Permission Mode, Directives, Placeholders, 6-State Action, Mentions)

enum OrbitMacComposerLogic {
    /// Resting height of the wrapped NSTextView inside the Composer (`8pt` top + `30pt` + `2pt` bottom = `40pt`, matching Tauri `min-h-[40px]`).
    static let minEditorHeight: CGFloat = 30
    /// Maximum expanded height before the Composer's internal NSScrollView scrolls vertically (matches Tauri `--orbit-composer-max-h: 200px`).
    static let maxEditorHeight: CGFloat = 200
    /// Text-editor horizontal margin matching Tauri `px-[14px]`.
    static let editorHorizontalPadding: CGFloat = 14
    /// Horizontal caret clearance (`lineFragmentPadding`) inside `NSTextView` so macOS's 2pt
    /// `NSTextInsertionIndicator` at column 0 is never clipped in half by `NSClipView`.
    static let editorCaretClearancePadding: CGFloat = 3
    /// Text-editor vertical container padding (`+ 4pt` `textContainerInset.height` => `12pt` top / `6pt` bottom, matching Tauri `pt-[12px] pb-[6px]`).
    static let editorTopPadding: CGFloat = 8
    static let editorBottomPadding: CGFloat = 2
    /// Bottom toolbar padding matching Tauri `px-2.5 pt-2 pb-2` (`10pt` / `8pt`).
    static let bottomBarHorizontalPadding: CGFloat = 10
    static let bottomBarVerticalPadding: CGFloat = 8

    static let standardPermissionModes: [FfiSessionMode] = [
        .default,
        .auto,
        .acceptEdits,
        .fullAccess,
    ]

    static let defaultFallbackProviders: [FfiProviderKind] = [
        .claudeCode,
        .codex,
        .antigravity,
    ]

    static func clampedEditorHeight(measuredHeight: CGFloat) -> CGFloat {
        guard measuredHeight.isFinite, measuredHeight > 0 else {
            return minEditorHeight
        }
        return min(maxEditorHeight, max(minEditorHeight, ceil(measuredHeight)))
    }

    static func scaledEditorHeightBounds(forReadingFontSize readingFontSize: CGFloat) -> (min: CGFloat, max: CGFloat) {
        let fontScale = max(0.85, min(1.35, readingFontSize / 14.0))
        return (
            min: ceil(minEditorHeight * fontScale),
            max: ceil(maxEditorHeight * fontScale)
        )
    }

    static func clampedEditorHeight(measuredHeight: CGFloat, fontScale: CGFloat) -> CGFloat {
        let clampedScale = min(1.35, max(0.85, fontScale.isFinite ? fontScale : 1.0))
        let scaledMin = ceil(minEditorHeight * clampedScale)
        let scaledMax = ceil(maxEditorHeight * clampedScale)
        guard measuredHeight.isFinite, measuredHeight > 0 else {
            return scaledMin
        }
        return min(scaledMax, max(scaledMin, ceil(measuredHeight)))
    }

    // MARK: - Permission Mode Parity (`composer-constants.tsx`, `composer-mode-picker.tsx`)

    static func normalizePermissionMode(_ mode: FfiSessionMode) -> FfiSessionMode {
        switch mode {
        case .plan:
            return .default
        default:
            return mode
        }
    }

    static func permissionModeLabel(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .plan:
            return OrbitL10n.tr("Always Ask")
        case .auto:
            return OrbitL10n.tr("composer.modeAuto", defaultValue: "Auto")
        case .acceptEdits:
            return OrbitL10n.tr("Accept Edits")
        case .fullAccess:
            return OrbitL10n.tr("Full Access")
        case let .custom(name):
            return name
        }
    }

    static func permissionModeDescription(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .plan:
            return OrbitL10n.tr(
                "composer.modeAlwaysAskDesc",
                defaultValue: "Require approval before file edits and commands"
            )
        case .auto:
            return OrbitL10n.tr(
                "composer.modeAutoDesc",
                defaultValue: "Auto-approve low-risk reads & tests via Guardian; ask on risky actions"
            )
        case .acceptEdits:
            return OrbitL10n.tr(
                "composer.modeAcceptEditsDesc",
                defaultValue: "Auto-approve file edits, ask before commands"
            )
        case .fullAccess:
            return OrbitL10n.tr(
                "composer.modeFullAccessDesc",
                defaultValue: "Edit files and run commands without prompts"
            )
        case .custom:
            return OrbitL10n.tr("common.custom", defaultValue: "Custom permission mode")
        }
    }

    static func permissionModeShortDescription(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .plan:
            return OrbitL10n.tr(
                "composer.modeAlwaysAskShortDesc",
                defaultValue: "Confirm file edits and shell commands"
            )
        case .auto:
            return OrbitL10n.tr(
                "composer.modeAutoShortDesc",
                defaultValue: "Guardian risk filter"
            )
        case .acceptEdits:
            return OrbitL10n.tr(
                "composer.modeAcceptEditsShortDesc",
                defaultValue: "Auto-approve edits, ask for commands"
            )
        case .fullAccess:
            return OrbitL10n.tr(
                "composer.modeFullAccessShortDesc",
                defaultValue: "Run edits and commands without prompting"
            )
        case .custom:
            return OrbitL10n.tr("common.custom", defaultValue: "Custom")
        }
    }

    static func permissionModeSymbol(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .plan, .custom:
            return "shield"
        case .auto:
            return "checkmark.shield"
        case .acceptEdits:
            return "pencil.line"
        case .fullAccess:
            return "shield.slash"
        }
    }

    static func nextCycledPermissionMode(after current: FfiSessionMode) -> FfiSessionMode {
        let normalized = normalizePermissionMode(current)
        guard let idx = standardPermissionModes.firstIndex(of: normalized) else {
            return standardPermissionModes[0]
        }
        return standardPermissionModes[(idx + 1) % standardPermissionModes.count]
    }

    static var piModeLimitedHint: String {
        OrbitL10n.tr(
            "composer.piModeLimitedHint",
            defaultValue: "Pi runtime treats Always Ask, Auto, and Accept Edits identically."
        )
    }

    // MARK: - Inline Directive Token Chips, Submission Routing, Enter Action & 14 Dynamic Placeholders

    struct DirectiveTokenizeResult: Equatable, Sendable {
        let directive: OrbitSlashDirectiveKind
        let remainingText: String
        let cursorUtf16Offset: Int
    }

    struct DirectiveChipPresentation: Equatable, Sendable {
        let directive: OrbitSlashDirectiveKind
        let commandLabel: String
        let displayLabel: String
        let sfSymbol: String
        let description: String
        let isPlanTint: Bool
        let allowsEmptySubmission: Bool
    }

    static func parseDirectiveToken(_ raw: String?) -> OrbitSlashDirectiveKind? {
        guard let raw else { return nil }
        let normalized = OrbitSlashCommandLogic.normalizeDirectiveLabel(raw).lowercased()
        guard !normalized.isEmpty else { return nil }
        return OrbitSlashDirectiveKind(rawValue: normalized)
    }

    /// Space-tokenizes a leading `/command` (e.g. `/btw `, `/goal `, `/plan `, `/orbit-committee `)
    /// into an active `OrbitSlashDirectiveKind` chip while preserving any trailing draft text.
    static func tryTokenizeLeadingDirectiveOnSpace(
        text: String,
        cursorUtf16Offset: Int,
        currentDirective: OrbitSlashDirectiveKind?
    ) -> DirectiveTokenizeResult? {
        guard currentDirective == nil else { return nil }
        let ns = text as NSString
        let clampedCursor = min(max(0, cursorUtf16Offset), ns.length)
        guard clampedCursor > 1 else { return nil }

        let beforeCursor = ns.substring(to: clampedCursor)
        let trimmedBefore = beforeCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBefore.hasPrefix("/") else { return nil }
        let candidateSlug = String(trimmedBefore.dropFirst()).lowercased()
        guard !candidateSlug.isEmpty,
              !candidateSlug.contains(where: \.isWhitespace),
              let directive = OrbitSlashDirectiveKind(rawValue: candidateSlug) else {
            return nil
        }

        let afterCursor = ns.substring(from: clampedCursor)
        var cleanedAfter = afterCursor
        while cleanedAfter.hasPrefix(" ") || cleanedAfter.hasPrefix("\t") {
            cleanedAfter.removeFirst()
        }
        return DirectiveTokenizeResult(
            directive: directive,
            remainingText: cleanedAfter,
            cursorUtf16Offset: 0
        )
    }

    /// Backspace at caret index 0 (with zero selection and no active IME composition) cleanly clears the directive chip.
    static func shouldClearDirectiveOnBackspace(
        selection: NSRange,
        hasMarkedText: Bool,
        currentDirective: OrbitSlashDirectiveKind?
    ) -> Bool {
        currentDirective != nil && !hasMarkedText && selection.location == 0 && selection.length == 0
    }

    static func directiveChipPresentation(for directive: OrbitSlashDirectiveKind) -> DirectiveChipPresentation {
        let description: String = {
            switch directive {
            case .btw:
                return OrbitL10n.tr(
                    "composer.slashDescBtw",
                    defaultValue: "Ask a quick question without interrupting the main conversation"
                )
            case .goal:
                return OrbitL10n.tr(
                    "composer.slashDescGoal",
                    defaultValue: "Run until the specified goal is completed"
                )
            case .plan:
                return OrbitL10n.tr(
                    "composer.slashDescPlan",
                    defaultValue: "Plan carefully before executing a task"
                )
            case .review:
                return OrbitL10n.tr(
                    "composer.slashDescReview",
                    defaultValue: "Attach working tree diff for an engineering code review"
                )
            case .compact:
                return OrbitL10n.tr(
                    "composer.slashDescCompact",
                    defaultValue: "Summarize and compact conversation context"
                )
            case .orbit:
                return OrbitL10n.tr(
                    "composer.slashDescOrbit",
                    defaultValue: "Orchestrate specialist agents across profiles & hosts"
                )
            case .orbitHandoff:
                return OrbitL10n.tr(
                    "composer.slashDescOrbitHandoff",
                    defaultValue: "Hand off the current task to a specialist profile or worktree"
                )
            case .orbitCommittee:
                return OrbitL10n.tr(
                    "composer.slashDescOrbitCommittee",
                    defaultValue: "Plan across 2 model families, synthesize, implement & review"
                )
            case .orbitAdvisor:
                return OrbitL10n.tr(
                    "composer.slashDescOrbitAdvisor",
                    defaultValue: "Get an independent read-only review from another model family"
                )
            }
        }()

        return DirectiveChipPresentation(
            directive: directive,
            commandLabel: "/\(directive.rawValue)",
            displayLabel: directive.rawValue,
            sfSymbol: OrbitSlashCommandLogic.sfSymbolName(id: directive.rawValue),
            description: description,
            isPlanTint: directive == .plan,
            allowsEmptySubmission: directive == .review
                || directive == .compact
                || directive == .btw
        )
    }

    static func resolveSubmission(
        directiveRaw: String?,
        draft: String
    ) -> OrbitComposerSubmissionResolution {
        OrbitSlashCommandLogic.resolveComposerSubmission(
            directive: parseDirectiveToken(directiveRaw),
            draft: draft
        )
    }

    static func resolveEnterAction(
        isReturnKey: Bool,
        metaKey: Bool,
        ctrlKey: Bool,
        shiftKey: Bool,
        altKey: Bool,
        sendOnEnter: Bool,
        isTurnBusy: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior = .queue,
        isAwaitingPermission: Bool = false
    ) -> OrbitComposerEnterAction {
        OrbitSlashCommandLogic.resolveComposerEnterAction(
            key: isReturnKey ? "Enter" : "",
            metaKey: metaKey,
            ctrlKey: ctrlKey,
            shiftKey: shiftKey,
            altKey: altKey,
            enterToSend: sendOnEnter,
            isTurnBusy: isTurnBusy,
            activeTurnSendBehavior: activeTurnSendBehavior,
            isAwaitingPermission: isAwaitingPermission
        )
    }

    static func alternateSendShortcutLabel(sendOnEnter: Bool) -> String {
        sendOnEnter ? "⌘↵" : "⌘⇧↵"
    }

    // MARK: - Canonical Active-Turn Prompt Dispatch Mode (1:1 Parity with Tauri `resolvePromptDispatchMode`)

    public enum OrbitPromptDispatchMode: Equatable, Sendable {
        case sendIdle
        case steer
        case enqueueServer
        case sendQueueFallback
    }

    /// Resolves whether a submitted prompt should dispatch immediately to an idle session,
    /// steer an active turn, enqueue into the daemon's editable/reorderable server queue shelf,
    /// or fall back to wire `ActiveTurnBehavior.queue` on older daemons without server queues.
    /// Enforces Option A (never steer while awaiting permission/question/plan approval) and keeps
    /// Personal Router follow-ups non-destructively queued while busy.
    public static func resolvePromptDispatchMode(
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        isPersonalRouter: Bool,
        supportsServerQueue: Bool,
        wantsSteer: Bool
    ) -> OrbitPromptDispatchMode {
        if !isForegroundRunning && !isAwaitingPermission {
            return .sendIdle
        }
        if wantsSteer && !isAwaitingPermission && !isPersonalRouter {
            return .steer
        }
        return supportsServerQueue ? .enqueueServer : .sendQueueFallback
    }

    static func resolvePlaceholderState(
        slashDirectiveRaw: String?,
        isPersonalAgentSession: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool
    ) -> OrbitComposerPlaceholderState {
        OrbitSlashCommandLogic.resolvePlaceholderState(
            slashDirective: parseDirectiveToken(slashDirectiveRaw),
            isPersonalAgentSession: isPersonalAgentSession,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnSendBehavior,
            hasCurrentAgent: hasCurrentAgent,
            isDraft: isDraft
        )
    }

    static func placeholderText(
        for state: OrbitComposerPlaceholderState,
        sendOnEnter: Bool = true
    ) -> String {
        let shortcut = alternateSendShortcutLabel(sendOnEnter: sendOnEnter)
        let template: String = {
            switch state {
            case .defaultPrompt:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Ask anything, @ to mention, / for actions"
                )
            case .followUp:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Ask a follow-up, @ to mention, / for actions"
                )
            case .running:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Ask a follow-up, or {shortcut} to steer…"
                )
            case .runningSteer:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Steer running agent, or {shortcut} to queue…"
                )
            case .awaitingApproval:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Queue a follow-up while awaiting approval…"
                )
            case .personalAgent:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Tell me what you need—I'll route and follow through…"
                )
            case .btw:
                return OrbitL10n.tr(state.rawValue, defaultValue: "Ask a side question…")
            case .goal:
                return OrbitL10n.tr(state.rawValue, defaultValue: "Describe the goal…")
            case .plan:
                return OrbitL10n.tr(state.rawValue, defaultValue: "Describe what you want to plan…")
            case .review:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Optional review focus… (Enter to review working tree)"
                )
            case .compact:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Optional focus to preserve… (Enter to compact now)"
                )
            case .orbit:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Describe the task to orchestrate across agents…"
                )
            case .orbitHandoff:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Describe the task to hand off to a specialist…"
                )
            case .orbitCommittee:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Describe the feature or design for committee planning…"
                )
            case .orbitAdvisor:
                return OrbitL10n.tr(
                    state.rawValue,
                    defaultValue: "Ask for an independent review or second opinion…"
                )
            }
        }()
        return template.replacingOccurrences(of: "{shortcut}", with: shortcut)
    }

    static func resolveDynamicPlaceholder(
        slashDirectiveRaw: String?,
        isPersonalAgentSession: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool,
        sendOnEnter: Bool
    ) -> String {
        let state = resolvePlaceholderState(
            slashDirectiveRaw: slashDirectiveRaw,
            isPersonalAgentSession: isPersonalAgentSession,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnSendBehavior,
            hasCurrentAgent: hasCurrentAgent,
            isDraft: isDraft
        )
        return placeholderText(for: state, sendOnEnter: sendOnEnter)
    }

    // MARK: - 6-State Composer Action Button (`send`, `stop`, `queue`, `steer`, `voice`, `paProcessing`)

    enum ComposerActionKind: String, CaseIterable, Equatable, Hashable, Sendable {
        case send
        case stop
        case queue
        case steer
        case voice
        case paProcessing
    }

    struct ComposerActionButtonState: Equatable, Hashable, Sendable {
        let kind: ComposerActionKind
        let isEnabled: Bool
        let isSubmitting: Bool
        let isVoiceRecording: Bool
        let sfSymbol: String
        let accessibilityLabel: String
        let tooltip: String
    }

    static func resolveActionButtonState(
        hasPayload: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        isPersonalAgentSession: Bool,
        isSubmitting: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        sendOnEnter: Bool,
        voiceEnabled: Bool = false,
        voiceRecording: Bool = false,
        voiceTranscribing: Bool = false
    ) -> ComposerActionButtonState {
        let altShortcut = alternateSendShortcutLabel(sendOnEnter: sendOnEnter)

        if voiceRecording {
            let label = OrbitL10n.tr("Stop Voice Recording")
            return ComposerActionButtonState(
                kind: .voice,
                isEnabled: true,
                isSubmitting: false,
                isVoiceRecording: true,
                sfSymbol: "stop.fill",
                accessibilityLabel: label,
                tooltip: label
            )
        }

        if isPersonalAgentSession && isForegroundRunning && !hasPayload {
            let label = OrbitL10n.tr("Processing")
            return ComposerActionButtonState(
                kind: .paProcessing,
                isEnabled: true,
                isSubmitting: false,
                isVoiceRecording: false,
                sfSymbol: "stop.fill",
                accessibilityLabel: label,
                tooltip: OrbitL10n.tr("composer.stopGeneration", defaultValue: "Stop generation")
            )
        }

        if isForegroundRunning && !hasPayload {
            let label = OrbitL10n.tr("Stop Agent")
            return ComposerActionButtonState(
                kind: .stop,
                isEnabled: true,
                isSubmitting: false,
                isVoiceRecording: false,
                sfSymbol: "stop.fill",
                accessibilityLabel: label,
                tooltip: "\(OrbitL10n.tr("composer.stopGeneration", defaultValue: "Stop generation")) (Esc Esc)"
            )
        }

        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        if hasPayload && isTurnBusy {
            if !isAwaitingPermission && activeTurnSendBehavior == .steer {
                let tooltip = OrbitL10n.tr(
                    "composer.steerFollowUpHint",
                    defaultValue: "Steer now · {shortcut} queue instead"
                ).replacingOccurrences(of: "{shortcut}", with: altShortcut)
                return ComposerActionButtonState(
                    kind: .steer,
                    isEnabled: !isSubmitting,
                    isSubmitting: isSubmitting,
                    isVoiceRecording: false,
                    sfSymbol: "arrow.up.circle.fill",
                    accessibilityLabel: OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"),
                    tooltip: tooltip
                )
            }
            let tooltip: String = isAwaitingPermission
                ? OrbitL10n.tr(
                    "composer.queueAwaitingApprovalHint",
                    defaultValue: "Queue follow-up (sends after approval)"
                )
                : OrbitL10n.tr(
                    "composer.queueFollowUpHint",
                    defaultValue: "Queue follow-up · {shortcut} steer now"
                ).replacingOccurrences(of: "{shortcut}", with: altShortcut)
            return ComposerActionButtonState(
                kind: .queue,
                isEnabled: !isSubmitting,
                isSubmitting: isSubmitting,
                isVoiceRecording: false,
                sfSymbol: "arrow.up.circle.fill",
                accessibilityLabel: OrbitL10n.tr("Queue Follow-Up"),
                tooltip: tooltip
            )
        }

        if hasPayload {
            let sendHint = sendOnEnter
                ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline"))"
                : "⌘↵ \(OrbitL10n.tr("Send"))"
            return ComposerActionButtonState(
                kind: .send,
                isEnabled: !isSubmitting,
                isSubmitting: isSubmitting,
                isVoiceRecording: false,
                sfSymbol: "arrow.up",
                accessibilityLabel: OrbitL10n.tr("Send Prompt"),
                tooltip: "\(OrbitL10n.tr("Send Prompt")) (\(sendHint))"
            )
        }

        if voiceEnabled {
            let label = voiceTranscribing
                ? OrbitL10n.tr("Transcribing…")
                : OrbitL10n.tr("Voice Input")
            return ComposerActionButtonState(
                kind: .voice,
                isEnabled: !voiceTranscribing,
                isSubmitting: voiceTranscribing,
                isVoiceRecording: false,
                sfSymbol: "mic.fill",
                accessibilityLabel: label,
                tooltip: label
            )
        }

        return ComposerActionButtonState(
            kind: .send,
            isEnabled: false,
            isSubmitting: isSubmitting || voiceTranscribing,
            isVoiceRecording: false,
            sfSymbol: "arrow.up",
            accessibilityLabel: OrbitL10n.tr("Send Prompt"),
            tooltip: OrbitL10n.tr("Send Prompt")
        )
    }

    // MARK: - Inline Mention Span & Atomic Deletion Forwarding (`OrbitInlineMentionsLogic`)

    static func findInlineMentionSpans(
        in text: String,
        mentions: [OrbitInlineMentionTarget]
    ) -> [OrbitInlineMentionSpan] {
        OrbitInlineMentionsLogic.findSpans(in: text, mentions: mentions)
    }

    static func resolveAtomicMentionBackspace(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        OrbitInlineMentionsLogic.resolveAtomicBackspace(
            text: text,
            selectionStart: selectionStart,
            selectionEnd: selectionEnd,
            mentions: mentions
        )
    }

    static func resolveAtomicMentionDelete(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        OrbitInlineMentionsLogic.resolveAtomicDelete(
            text: text,
            selectionStart: selectionStart,
            selectionEnd: selectionEnd,
            mentions: mentions
        )
    }
}
