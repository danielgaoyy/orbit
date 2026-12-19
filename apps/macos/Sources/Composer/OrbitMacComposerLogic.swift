import CoreGraphics
import Foundation

// MARK: - Pure Testable Composer Logic (Auto-Grow, Directives, Placeholders, 6-State Action, Model Catalog, Orchestrator Grouping, ACP/Hermes, Permission Mode)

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
            return OrbitL10n.tr("Auto")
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
                || directive == .goal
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

    // MARK: - Provider, ACP/Hermes, Model Metadata, 3-Level Orchestrator Grouping & Thinking Effort

    static func providerKey(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "claude_code"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .acp: return "acp"
        }
    }

    static func providerDisplayName(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .openCode: return "OpenCode"
        case .geminiCli: return "Gemini CLI"
        case .cursorAgent: return "Cursor Agent"
        case .copilot: return "GitHub Copilot"
        case .goose: return "Goose"
        case .pi: return "Pi"
        case .kimi: return "Kimi"
        case .cline: return "Cline"
        case .mistralVibe: return "Mistral Vibe"
        case .augment: return "Augment"
        case .acp: return "ACP"
        }
    }

    static func providerShortAlias(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "AGY"
        case .openCode: return "OpenCode"
        case .geminiCli: return "Gemini"
        case .cursorAgent: return "Cursor"
        case .copilot: return "Copilot"
        case .goose: return "Goose"
        case .pi: return "Pi"
        case .kimi: return "Kimi"
        case .cline: return "Cline"
        case .mistralVibe: return "Vibe"
        case .augment: return "Augment"
        case .acp: return "ACP"
        }
    }

    static func installedAcpAgents(
        from acpAgents: [FfiAcpAgentAvailability]
    ) -> [FfiAcpAgentAvailability] {
        acpAgents.filter { $0.installed && $0.spec.enabled }
    }

    static func selectableProviders(
        from catalogs: [FfiProviderModelCatalog],
        currentProvider: FfiProviderKind,
        acpAgents: [FfiAcpAgentAvailability] = []
    ) -> [FfiProviderKind] {
        let hasInstalledAcp = !installedAcpAgents(from: acpAgents).isEmpty
        var result: [FfiProviderKind] = []
        var seen: Set<FfiProviderKind> = []

        for catalog in catalogs where !catalog.models.isEmpty {
            if catalog.provider == .acp && !hasInstalledAcp {
                continue
            }
            if seen.insert(catalog.provider).inserted {
                result.append(catalog.provider)
            }
        }
        if hasInstalledAcp && seen.insert(.acp).inserted {
            result.append(.acp)
        }
        if result.isEmpty {
            for provider in defaultFallbackProviders where seen.insert(provider).inserted {
                result.append(provider)
            }
        }
        if seen.insert(currentProvider).inserted {
            result.insert(currentProvider, at: 0)
        }
        return result
    }

    static func convertEffort(_ effort: OrbitReasoningEffort) -> FfiReasoningEffort {
        switch effort {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }

    static func convertEffort(_ effort: FfiReasoningEffort) -> OrbitReasoningEffort {
        switch effort {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }

    static func stripAgyEffortSuffix(_ modelId: String) -> String {
        OrbitModelMetadataLogic.stripAgyEffortSuffix(modelId).baseId
    }

    static func stripAgyEffortSuffixWithEffort(
        _ modelId: String
    ) -> (baseId: String, inferredEffort: FfiReasoningEffort?) {
        let stripped = OrbitModelMetadataLogic.stripAgyEffortSuffix(modelId)
        return (stripped.baseId, stripped.inferredEffort.map(convertEffort))
    }

    static func prettifyModelSlug(_ rawId: String, provider: FfiProviderKind) -> String {
        OrbitModelMetadataLogic.prettifyModelSlug(rawId, provider: providerKey(provider))
    }

    static func estimateContextWindowLabel(
        provider: FfiProviderKind,
        modelId: String?
    ) -> String? {
        OrbitModelMetadataLogic.estimateContextWindowLabel(
            provider: providerKey(provider),
            modelId: modelId
        )
    }

    static func resolveActiveModelSpec(
        modelId: String?,
        catalog: FfiProviderModelCatalog?
    ) -> FfiProviderModelSpec? {
        guard let catalog, !catalog.models.isEmpty else { return nil }
        if let raw = modelId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let exact = catalog.models.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
                return exact
            }
            if catalog.provider == .antigravity {
                let stripped = stripAgyEffortSuffix(raw)
                if let matched = catalog.models.first(where: { $0.id.caseInsensitiveCompare(stripped) == .orderedSame }) {
                    return matched
                }
            }
            if catalog.provider == .claudeCode {
                let lowered = raw.lowercased()
                if let byFamily = catalog.models.first(where: { $0.id.lowercased().contains("-\(lowered)-") }) {
                    return byFamily
                }
            }
        }
        if let configured = catalog.configuredDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           let matched = catalog.models.first(where: { $0.id.caseInsensitiveCompare(configured) == .orderedSame }) {
            return matched
        }
        return catalog.models.first(where: \.isDefault) ?? catalog.models.first
    }

    static func displayModelLabel(
        modelId: String?,
        spec: FfiProviderModelSpec?,
        provider: FfiProviderKind,
        providerLabel: String? = nil
    ) -> String {
        if let label = spec?.label.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return formatModelLabel(label, provider: provider)
        }
        if let raw = modelId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return formatModelLabel(raw, provider: provider)
        }
        if let providerLabel = providerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !providerLabel.isEmpty {
            return providerLabel
        }
        return providerDisplayName(provider)
    }

    static func formatModelLabel(_ rawLabel: String, provider: FfiProviderKind) -> String {
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .claudeCode,
           trimmed.lowercased().hasPrefix("claude "),
           trimmed.count > 7 {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    struct ComposerModelPresentation: Equatable, Sendable {
        let provider: FfiProviderKind
        let modelId: String?
        let modelLabel: String
        let effort: FfiReasoningEffort?
        let isFastActive: Bool
        let tooltip: String
        let acpAgentId: String?
        let contextWindowLabel: String?

        init(
            provider: FfiProviderKind,
            modelId: String?,
            modelLabel: String,
            effort: FfiReasoningEffort?,
            isFastActive: Bool,
            tooltip: String,
            acpAgentId: String? = nil,
            contextWindowLabel: String? = nil
        ) {
            self.provider = provider
            self.modelId = modelId
            self.modelLabel = modelLabel
            self.effort = effort
            self.isFastActive = isFastActive
            self.tooltip = tooltip
            self.acpAgentId = acpAgentId
            self.contextWindowLabel = contextWindowLabel
        }
    }

    /// Single source of truth for resolving active thinking effort across the Composer pill,
    /// `OrbitMacAppStore.effectiveComposerEffort`, `NSMenu` checkmarks, and `createSession`.
    /// Precedence matches Tauri/Rust catalog defaults:
    /// desired -> model.defaultEffort -> catalog.configuredDefaultEffort -> option.isDefault -> first.
    static func resolveEffectiveEffort(
        spec: FfiProviderModelSpec?,
        provider: FfiProviderKind,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        if provider == .acp { return nil }
        let options = thinkingOptions(for: spec, provider: provider)
        guard !options.isEmpty else { return nil }
        if let desired, options.contains(where: { $0.effort == desired }) {
            return desired
        }
        if let modelDefault = spec?.defaultEffort, options.contains(where: { $0.effort == modelDefault }) {
            return modelDefault
        }
        if let catalogDefault, options.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        if let optionDefault = options.first(where: \.isDefault)?.effort {
            return optionDefault
        }
        return options.first?.effort
    }

    /// Resolves provider, model ID, display label, active thinking effort, Fast Mode badge, ACP/Hermes
    /// label, context window hint, and tooltip in a single linear pass over the provider catalog.
    static func resolveModelPresentation(
        provider: FfiProviderKind,
        rawModel: String?,
        providerLabel: String?,
        activeEffort: FfiReasoningEffort?,
        activeFastMode: Bool?,
        catalog: FfiProviderModelCatalog?,
        acpAgentId: String? = nil,
        acpAgents: [FfiAcpAgentAvailability] = []
    ) -> ComposerModelPresentation {
        if provider == .acp {
            let installed = installedAcpAgents(from: acpAgents)
            let resolvedAcpId: String? = {
                if let explicit = acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                return installed.first?.spec.id
            }()
            let acpMatch = resolvedAcpId.flatMap { targetId in
                acpAgents.first(where: { $0.spec.id == targetId })
            }
            let acpName: String = {
                if resolvedAcpId == "hermes" { return "Hermes" }
                if let specName = acpMatch?.spec.name.trimmingCharacters(in: .whitespacesAndNewlines),
                   !specName.isEmpty {
                    return specName
                }
                if let label = providerLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty {
                    return label
                }
                return resolvedAcpId ?? OrbitL10n.tr("composer.acpAgentFallback", defaultValue: "ACP Agent")
            }()
            let cleanRawModel = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedSpec = cleanRawModel.flatMap { target in
                acpMatch?.availableModels.first(where: { $0.id.caseInsensitiveCompare(target) == .orderedSame })
            }
            let modelDisplay: String? = {
                guard let cleanRawModel, !cleanRawModel.isEmpty else { return nil }
                if resolvedAcpId == "hermes" {
                    let formatted = OrbitHermesAccountModels.formatModelDisplay(
                        id: matchedSpec?.id ?? cleanRawModel,
                        label: matchedSpec?.label
                    )
                    return formatted.name.isEmpty ? cleanRawModel : formatted.name
                }
                if let specLabel = matchedSpec?.label.trimmingCharacters(in: .whitespacesAndNewlines),
                   !specLabel.isEmpty {
                    return specLabel
                }
                return cleanRawModel
            }()
            let triggerLabel = modelDisplay.map { "\(acpName) · \($0)" } ?? acpName
            let tooltip = modelDisplay.map { "\(acpName) · \($0)" } ?? acpName
            return ComposerModelPresentation(
                provider: .acp,
                modelId: matchedSpec?.id ?? cleanRawModel,
                modelLabel: triggerLabel,
                effort: nil,
                isFastActive: false,
                tooltip: tooltip,
                acpAgentId: resolvedAcpId,
                contextWindowLabel: nil
            )
        }

        let spec = resolveActiveModelSpec(modelId: rawModel, catalog: catalog)
        let modelId = spec?.id ?? rawModel ?? catalog?.configuredDefaultModel
        let modelLabel = displayModelLabel(
            modelId: rawModel,
            spec: spec,
            provider: provider,
            providerLabel: providerLabel
        )
        let inferredEffort: FfiReasoningEffort? = {
            if activeEffort != nil { return activeEffort }
            if provider == .antigravity, let rawModel, !rawModel.isEmpty {
                return stripAgyEffortSuffixWithEffort(rawModel).inferredEffort
            }
            return nil
        }()
        let resolvedEffort = resolveEffectiveEffort(
            spec: spec,
            provider: provider,
            desired: inferredEffort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let supportsFast = modelSupportsFastMode(provider: provider, spec: spec)
        let isFastActive = supportsFast && (activeFastMode ?? false)
        let contextLabel = estimateContextWindowLabel(provider: provider, modelId: modelId)
        let tooltip: String = {
            if let resolvedEffort {
                return "\(modelLabel) · \(effortLabel(resolvedEffort))"
            }
            return modelLabel
        }()
        return ComposerModelPresentation(
            provider: provider,
            modelId: modelId,
            modelLabel: modelLabel,
            effort: resolvedEffort,
            isFastActive: isFastActive,
            tooltip: tooltip,
            acpAgentId: nil,
            contextWindowLabel: contextLabel
        )
    }

    struct ModelPickerRow: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let description: String
        let defaultEffort: FfiReasoningEffort?
        let thinkingOptions: [FfiThinkingOptionSpec]
        let supportsFastMode: Bool

        var hasFlyout: Bool {
            !thinkingOptions.isEmpty || supportsFastMode
        }
    }

    enum ModelPickerEntry: Identifiable, Equatable, Sendable {
        case model(ModelPickerRow)
        case orchestratorGroup(id: String, label: String, children: [ModelPickerRow])

        var id: String {
            switch self {
            case let .model(row):
                return "model:\(row.id)"
            case let .orchestratorGroup(id, _, _):
                return id
            }
        }
    }

    static func buildModelPickerRows(
        for provider: FfiProviderKind,
        catalog: FfiProviderModelCatalog?,
        activeProvider: FfiProviderKind,
        activeModelId: String?
    ) -> [ModelPickerRow] {
        let baseModels: [FfiProviderModelSpec] = {
            if let models = catalog?.models, !models.isEmpty {
                return models
            }
            return [
                FfiProviderModelSpec(
                    id: "default",
                    label: OrbitL10n.tr("Default"),
                    description: "",
                    isDefault: true,
                    defaultEffort: catalog?.configuredDefaultEffort,
                    thinkingOptions: thinkingOptions(for: nil, provider: provider),
                    supportsFastMode: false
                ),
            ]
        }()

        var rows: [ModelPickerRow] = []
        if provider == activeProvider,
           let rawActive = activeModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawActive.isEmpty,
           resolveActiveModelSpec(modelId: rawActive, catalog: catalog) == nil,
           !baseModels.contains(where: { $0.id.caseInsensitiveCompare(rawActive) == .orderedSame }) {
            rows.append(
                ModelPickerRow(
                    id: rawActive,
                    label: formatModelLabel(rawActive, provider: provider),
                    description: rawActive,
                    defaultEffort: .medium,
                    thinkingOptions: thinkingOptions(for: nil, provider: provider),
                    supportsFastMode: false
                )
            )
        }

        for model in baseModels {
            rows.append(
                ModelPickerRow(
                    id: model.id,
                    label: formatModelLabel(model.label, provider: provider),
                    description: model.description,
                    defaultEffort: model.defaultEffort,
                    thinkingOptions: model.thinkingOptions,
                    supportsFastMode: modelSupportsFastMode(provider: provider, spec: model)
                )
            )
        }
        return rows
    }

    /// Groups Antigravity `Orchestrator (Neon/Carbon/Argon)` models into a 3-level cascading group
    /// (`Orchestrator` -> resolved sibling model -> thinking effort) via `OrbitModelMetadataLogic`.
    static func buildGroupedModelPickerEntries(
        for provider: FfiProviderKind,
        catalog: FfiProviderModelCatalog?,
        activeProvider: FfiProviderKind,
        activeModelId: String?
    ) -> [ModelPickerEntry] {
        let rows = buildModelPickerRows(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activeModelId
        )
        guard provider == .antigravity else {
            return rows.map { .model($0) }
        }

        let rowsByKey = Dictionary(
            uniqueKeysWithValues: rows.enumerated().map { idx, row in ("\(idx):\(row.id)", row) }
        )
        let leaves: [OrbitBrowsedModelLeaf] = rows.enumerated().map { idx, row in
            OrbitBrowsedModelLeaf(
                key: "\(idx):\(row.id)",
                id: row.id,
                label: row.label,
                description: row.description,
                defaultEffort: row.defaultEffort.map(convertEffort),
                thinkingOptions: row.thinkingOptions.map {
                    OrbitThinkingOptionItem(
                        effort: convertEffort($0.effort),
                        label: $0.label,
                        description: $0.description ?? ""
                    )
                },
                supportsFastMode: row.supportsFastMode
            )
        }

        let grouped = OrbitModelMetadataLogic.groupAntigravityOrchestratorModels(
            provider: providerKey(provider),
            leaves: leaves
        )

        return grouped.compactMap { entry -> ModelPickerEntry? in
            switch entry {
            case let .model(leaf):
                guard let original = rowsByKey[leaf.key] else { return nil }
                return .model(original)
            case let .group(key, label, children):
                let childRows: [ModelPickerRow] = children.compactMap { child in
                    guard let original = rowsByKey[child.key] else { return nil }
                    return ModelPickerRow(
                        id: original.id,
                        label: child.label,
                        description: original.description,
                        defaultEffort: original.defaultEffort,
                        thinkingOptions: original.thinkingOptions,
                        supportsFastMode: original.supportsFastMode
                    )
                }
                guard !childRows.isEmpty else { return nil }
                return .orchestratorGroup(id: key, label: label, children: childRows)
            }
        }
    }

    /// Resolves the thinking effort shown beside a Level-1 model row and committed on direct click.
    /// Matches Tauri (`resolveLeafEffort`): active model displays its active effort; any other model
    /// displays and directly commits its own default thinking effort.
    static func resolveRowTargetEffort(
        row: ModelPickerRow,
        isModelActive: Bool,
        activeEffort: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        guard !row.thinkingOptions.isEmpty else { return nil }
        if isModelActive,
           let activeEffort,
           row.thinkingOptions.contains(where: { $0.effort == activeEffort }) {
            return activeEffort
        }
        if let modelDefault = row.defaultEffort,
           row.thinkingOptions.contains(where: { $0.effort == modelDefault }) {
            return modelDefault
        }
        if let optionDefault = row.thinkingOptions.first(where: \.isDefault)?.effort {
            return optionDefault
        }
        if let catalogDefault,
           row.thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        return row.thinkingOptions.first?.effort
    }

    static func rowSecondaryLabel(
        row: ModelPickerRow,
        isModelActive: Bool,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool,
        catalogDefault: FfiReasoningEffort?
    ) -> String? {
        var parts: [String] = []
        if let effort = resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activeEffort,
            catalogDefault: catalogDefault
        ) {
            parts.append(effortLabel(effort, compact: true))
        }
        if isModelActive && isFastActive && row.supportsFastMode {
            parts.append(OrbitL10n.tr("Fast Mode"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Computes whether the Level-2 thinking flyout should flip left to stay within visible screen bounds.
    static func shouldFlipFlyoutLeft(
        level1MaxX: CGFloat,
        level1MinX: CGFloat,
        leftRailWidth: CGFloat,
        flyoutWidth: CGFloat,
        visibleScreenFrame: CGRect,
        edgeMargin: CGFloat = 12
    ) -> Bool {
        let fitsRight = level1MaxX + 6 + flyoutWidth <= visibleScreenFrame.maxX - edgeMargin
        if fitsRight { return false }
        let leftAnchorMinX = level1MinX - leftRailWidth
        return leftAnchorMinX - 6 - flyoutWidth >= visibleScreenFrame.minX + edgeMargin
    }

    static func modelSupportsFastMode(
        provider: FfiProviderKind,
        spec: FfiProviderModelSpec?
    ) -> Bool {
        if provider == .antigravity || provider == .acp {
            return false
        }
        return spec?.supportsFastMode ?? false
    }

    static func resolveSupportedEffort(
        spec: FfiProviderModelSpec?,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        if let spec, spec.thinkingOptions.isEmpty {
            return nil
        }
        guard let spec else {
            return desired ?? catalogDefault
        }
        if let desired, spec.thinkingOptions.contains(where: { $0.effort == desired }) {
            return desired
        }
        if let modelDef = spec.defaultEffort, spec.thinkingOptions.contains(where: { $0.effort == modelDef }) {
            return modelDef
        }
        if let catalogDefault, spec.thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        return spec.thinkingOptions.first?.effort
    }

    static func thinkingOptions(
        for spec: FfiProviderModelSpec?,
        provider: FfiProviderKind
    ) -> [FfiThinkingOptionSpec] {
        if let spec {
            return spec.thinkingOptions
        }
        switch provider {
        case .claudeCode, .codex, .antigravity:
            return [
                FfiThinkingOptionSpec(effort: .low, label: "Low", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: true),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .max, label: "Max", description: nil, isDefault: false),
            ]
        default:
            return []
        }
    }

    static func effortLabel(_ effort: FfiReasoningEffort, compact: Bool = false) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOff")
        case .low:
            return OrbitL10n.tr("composer.effortLow")
        case .medium:
            return OrbitL10n.tr(compact ? "composer.effortMediumCompact" : "composer.effortMedium")
        case .high:
            return OrbitL10n.tr("composer.effortHigh")
        case .xhigh:
            return OrbitL10n.tr(compact ? "composer.effortXhighCompact" : "composer.effortXhigh")
        case .max:
            return OrbitL10n.tr("composer.effortMax")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltra")
        }
    }

    static func effortDescription(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOffDesc", defaultValue: "Thinking disabled")
        case .low:
            return OrbitL10n.tr("composer.effortLowDesc", defaultValue: "Fast & concise")
        case .medium:
            return OrbitL10n.tr("composer.effortMediumDesc", defaultValue: "Balanced speed & depth")
        case .high:
            return OrbitL10n.tr("composer.effortHighDesc", defaultValue: "Greater reasoning depth")
        case .xhigh:
            return OrbitL10n.tr("composer.effortXhighDesc", defaultValue: "Extra deep reasoning")
        case .max:
            return OrbitL10n.tr("composer.effortMaxDesc", defaultValue: "Maximum reasoning budget")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltraDesc", defaultValue: "Max reasoning + delegation")
        }
    }
}
