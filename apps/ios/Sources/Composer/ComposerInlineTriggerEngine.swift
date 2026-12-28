import SwiftUI

// MARK: - Inline `/` Slash & `@` Mention Trigger Engine (Cached Outside `body`)

extension OmniComposerView {
    func mentionKey(query: String) -> MentionCacheKey {
        MentionCacheKey(
            query: query,
            draftScopeKey: store.composerDraftScopeKey,
            activeCwd: store.activeCwd,
            workspaceId: store.composerWorkspaceId,
            workspaceFilesCount: store.workspaceFilesList.count,
            hasGitReview: store.gitReview != nil
        )
    }

    var clampedCursorUtf16: Int {
        min(max(0, cursorUtf16Offset), composer.text.utf16.count)
    }

    func stringIndex(fromUtf16Offset utf16Offset: Int, in text: String) -> String.Index {
        let clamped = min(max(0, utf16Offset), text.utf16.count)
        var idx = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        while idx > text.utf16.startIndex && idx.samePosition(in: text) == nil {
            idx = text.utf16.index(before: idx)
        }
        return idx.samePosition(in: text) ?? text.endIndex
    }

    func triggerSignature(for trigger: OrbitComposerTrigger) -> String {
        "\(trigger.kind.rawValue):\(trigger.rangeLocationUtf16):\(trigger.rangeLengthUtf16):\(trigger.query)"
    }

    func currentRawActiveTrigger() -> OrbitComposerTrigger? {
        guard composer.isFocused || store.hasDemoComposerLaunch else { return nil }
        return OrbitComposerLogic.findActiveTrigger(in: composer.text, cursorUtf16Offset: clampedCursorUtf16)
    }

    func currentActiveMentionKey() -> MentionCacheKey? {
        guard let trigger = currentRawActiveTrigger(), trigger.kind == .mention else { return nil }
        return mentionKey(query: trigger.query)
    }

    var autocompleteMaxHeight: CGFloat {
        CGFloat(
            OrbitStageDisclosureScrollLogic.resolveAutocompleteMaxHeight(
                budgetLimit: Double(autocompleteHeightLimit),
                isCompact: verticalSizeClass == .compact,
                isMultilineOrLong: composer.text.contains("\n") || composer.text.utf16.count > 85,
                topPadding: Double(autocompleteTopPadding)
            )
        )
    }

    var autocompleteTopPadding: CGFloat {
        autocompleteHeightLimit > 0 ? min(OrbitSpacing.sm, autocompleteHeightLimit / 2) : 0
    }

    var isAutocompleteVisible: Bool {
        cachedSlashTrigger != nil || cachedMentionTrigger != nil
    }

    var activeAutocompleteCount: Int {
        if let slash = cachedSlashTrigger { return slash.commands.count }
        if let mention = cachedMentionTrigger { return mention.candidates.count }
        return 0
    }

    func clampSelectedAutocompleteIndex(for count: Int) {
        guard count > 0 else {
            if selectedAutocompleteIndex != nil { selectedAutocompleteIndex = nil }
            return
        }
        if let current = selectedAutocompleteIndex {
            if current >= count {
                selectedAutocompleteIndex = 0
            }
        }
    }

    func clearAutocompleteState(clearMentionCache: Bool) {
        if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
        if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
        if clearMentionCache && mentionCache != nil { mentionCache = nil }
        if selectedAutocompleteIndex != nil { selectedAutocompleteIndex = nil }
        setAutocompleteActive(false)
    }

    func refreshAutocompleteCache() {
        guard isMounted else { return }
        guard let trig = currentRawActiveTrigger() else {
            dismissedTriggerSignature = nil
            clearAutocompleteState(clearMentionCache: true)
            return
        }

        let signature = triggerSignature(for: trig)
        if let dismissed = dismissedTriggerSignature {
            if dismissed == signature {
                clearAutocompleteState(clearMentionCache: false)
                return
            }
            dismissedTriggerSignature = nil
        }

        switch trig.kind {
        case .slash:
            if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
            if mentionCache != nil { mentionCache = nil }
            guard trig.query.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ":") }) else {
                if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
                return
            }
            let commands = store.filterSlashCommands(query: trig.query)
            guard !commands.isEmpty,
                  Range(NSRange(location: trig.rangeLocationUtf16, length: trig.rangeLengthUtf16), in: composer.text) != nil else {
                if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
                return
            }
            let nextMatch = SlashTriggerMatch(
                rangeLocationUtf16: trig.rangeLocationUtf16,
                rangeLengthUtf16: trig.rangeLengthUtf16,
                query: trig.query,
                commands: commands
            )
            if cachedSlashTrigger?.query != nextMatch.query {
                selectedAutocompleteIndex = nil
            } else {
                clampSelectedAutocompleteIndex(for: commands.count)
            }
            if cachedSlashTrigger != nextMatch {
                cachedSlashTrigger = nextMatch
            }
            setAutocompleteActive(true)

        case .mention:
            if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
            if store.workspaceFilesList.isEmpty {
                store.refreshWorkspaceFiles()
            }
            if store.gitReview == nil {
                store.refreshGitReview()
            }
            let key = mentionKey(query: trig.query)
            let hasValidRange = OrbitTokenReplacementLogic.mentionRange(
                in: composer.text,
                caretUTF16Offset: clampedCursorUtf16
            ) != nil

            // Stale-while-revalidate: retain same-scope results while ranking the next keystroke
            // to avoid destroying and flickering the mention panel on every character.
            if let existing = mentionCache, existing.key.sameScope(as: key) {
                if hasValidRange && !existing.candidates.isEmpty {
                    if cachedMentionTrigger != existing {
                        cachedMentionTrigger = existing
                    }
                    clampSelectedAutocompleteIndex(for: existing.candidates.count)
                    setAutocompleteActive(true)
                } else {
                    if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
                    selectedAutocompleteIndex = nil
                    setAutocompleteActive(false)
                }
                if existing.key == key {
                    return
                }
            } else {
                mentionCache = nil
                if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
            }

            store.rankMentionCandidatesAsync(query: key.query, limit: 11) { candidates in
                guard isMounted, currentActiveMentionKey() == key else { return }
                let updated = MentionCache(key: key, candidates: candidates)
                mentionCache = updated
                let rangeStillValid = OrbitTokenReplacementLogic.mentionRange(
                    in: composer.text,
                    caretUTF16Offset: clampedCursorUtf16
                ) != nil
                if rangeStillValid && !candidates.isEmpty && dismissedTriggerSignature != signature {
                    cachedMentionTrigger = updated
                    clampSelectedAutocompleteIndex(for: candidates.count)
                    setAutocompleteActive(true)
                } else {
                    cachedMentionTrigger = nil
                    selectedAutocompleteIndex = nil
                    setAutocompleteActive(false)
                }
            }
        }
    }

    func moveAutocompleteSelection(delta: Int) {
        let count = activeAutocompleteCount
        guard count > 0 else { return }
        if let current = selectedAutocompleteIndex {
            selectedAutocompleteIndex = (current + delta + count) % count
        } else {
            selectedAutocompleteIndex = delta >= 0 ? 0 : (count - 1)
        }
        OrbitHaptics.trigger(.selection)
    }

    func confirmSelectedAutocomplete() {
        if let slash = cachedSlashTrigger, !slash.commands.isEmpty {
            let idx = selectedAutocompleteIndex.flatMap { slash.commands.indices.contains($0) ? $0 : nil } ?? 0
            executeSlashCommand(slash.commands[idx], trigger: slash)
        } else if let mention = cachedMentionTrigger, !mention.candidates.isEmpty {
            let idx = selectedAutocompleteIndex.flatMap { mention.candidates.indices.contains($0) ? $0 : nil } ?? 0
            OrbitHaptics.trigger(.selection)
            executeMentionSelect(mention.candidates[idx], key: mention.key)
        }
    }

    func dismissAutocompletePanel() {
        if let trig = currentRawActiveTrigger() {
            dismissedTriggerSignature = triggerSignature(for: trig)
        }
        clearAutocompleteState(clearMentionCache: false)
    }

    func setAutocompleteActive(_ active: Bool) {
        if composer.isAutocompleteActive != active { composer.isAutocompleteActive = active }
    }

    func collapseStrippedToken(before: String, after: String) -> (text: String, cursorUtf16: Int) {
        var beforeEnd = before.endIndex
        while beforeEnd > before.startIndex {
            let prev = before.index(before: beforeEnd)
            let ch = before[prev]
            if ch == " " || ch == "\t" {
                beforeEnd = prev
            } else {
                break
            }
        }
        var afterStart = after.startIndex
        while afterStart < after.endIndex {
            let ch = after[afterStart]
            if ch == " " || ch == "\t" {
                afterStart = after.index(after: afterStart)
            } else {
                break
            }
        }
        let cleanBefore = before[..<beforeEnd]
        let cleanAfter = after[afterStart...]
        if cleanBefore.isEmpty {
            return (String(cleanAfter), 0)
        }
        if cleanAfter.isEmpty {
            return (String(cleanBefore), cleanBefore.utf16.count)
        }
        return ("\(cleanBefore) \(cleanAfter)", cleanBefore.utf16.count + 1)
    }

    func promoteTrailingSpaceSlashDirectiveIfNeeded(in text: String) {
        // Never auto-rewrite and echo back a remote-synced draft typed on another device.
        guard composer.slashDirective == nil, !text.isEmpty, !composer.isActiveDraftFromRemote else { return }
        let safeUtf16 = min(max(0, cursorUtf16Offset), text.utf16.count)
        guard safeUtf16 > 0 else { return }
        let endIdx = stringIndex(fromUtf16Offset: safeUtf16, in: text)
        let before = String(text[..<endIdx])
        guard before.hasSuffix(" ") else { return }

        let withoutTrailingSpace = String(before.dropLast())
        let tokenStart = withoutTrailingSpace.lastIndex(where: { $0.isWhitespace })
            .map { withoutTrailingSpace.index(after: $0) }
            ?? withoutTrailingSpace.startIndex
        // Only promote leading slash directives; mid-sentence `/goal ` stays plain text.
        guard withoutTrailingSpace[..<tokenStart].allSatisfy({ $0.isWhitespace }) else { return }
        let token = String(withoutTrailingSpace[tokenStart...]).lowercased()
        guard token.hasPrefix("/"),
              let directive = OrbitSlashDirective(rawValue: String(token.dropFirst())) else {
            return
        }
        if directive == .compact && (store.isDraftNewSession || store.selectedAgentId == nil) {
            return
        }
        let collapsed = collapseStrippedToken(
            before: String(withoutTrailingSpace[..<tokenStart]),
            after: String(text[endIdx...])
        )
        composer.text = collapsed.text
        cursorUtf16Offset = collapsed.cursorUtf16
        store.applyQuickWorkflow(directive)
    }

    func executeSlashCommand(_ cmd: FfiSlashCommand, trigger: SlashTriggerMatch) {
        let text = composer.text
        guard let tokenRange = Range(
            NSRange(location: trigger.rangeLocationUtf16, length: trigger.rangeLengthUtf16),
            in: text
        ) else {
            clearAutocompleteState(clearMentionCache: false)
            return
        }
        let collapsed = collapseStrippedToken(
            before: String(text[..<tokenRange.lowerBound]),
            after: String(text[tokenRange.upperBound...])
        )
        composer.text = collapsed.text
        cursorUtf16Offset = collapsed.cursorUtf16
        selectedAutocompleteIndex = nil

        switch cmd.id {
        case "plan":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            store.applySessionMode(.plan)
            composer.slashDirective = .plan
            if !remaining.isEmpty {
                composer.text = remaining
                cursorUtf16Offset = remaining.utf16.count
            }
        case "goal":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch OrbitGoalSlashCommandLogic.classify(rawText: remaining, explicitDirectiveRaw: "goal") {
            case .clear:
                composer.text = ""
                cursorUtf16Offset = 0
                composer.slashDirective = nil
                if let active = store.activeGoalRunForSelectedAgent {
                    store.controlGoal(goalId: active.goalId, action: .cancel)
                } else {
                    store.showToast(OrbitL10n.tr("No active goal on this session"), isWarning: true)
                }
                return
            case .edit:
                composer.text = ""
                cursorUtf16Offset = 0
                composer.slashDirective = nil
                store.requestEditActiveGoal()
                return
            case .inspect, .start, .none:
                composer.slashDirective = .goal
                if !remaining.isEmpty {
                    composer.text = remaining
                    cursorUtf16Offset = remaining.utf16.count
                }
            }
        case "review":
            store.applyQuickWorkflow(.review)
        case "compact":
            if !store.isDraftNewSession && store.selectedAgentId != nil {
                store.applyQuickWorkflow(.compact)
            } else {
                store.hapticWarning()
                store.showToast(OrbitL10n.tr("Start an active session first to compact context"), isWarning: true)
            }
        case "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor":
            if let dir = OrbitSlashDirective(rawValue: cmd.id) {
                store.applyQuickWorkflow(dir)
            }
        case "ask", "supervised":
            store.applySessionMode(.default)
        case "auto":
            store.applySessionMode(.auto)
        case "edits":
            store.applySessionMode(.acceptEdits)
        case "fast":
            if store.currentComposerSupportsFastMode {
                store.setFastMode(!store.fastModeEnabled)
            } else {
                store.hapticWarning()
                store.showToast(OrbitL10n.tr("Fast Mode is not supported by this model"), isWarning: true)
            }
        case "full":
            store.applySessionMode(.fullAccess)
        case "diff":
            store.openGitDiff()
        case "files":
            store.openWorkspaceFiles()
        case "btw":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remaining.isEmpty {
                composer.text = ""
                cursorUtf16Offset = 0
                store.openSideQuestion(prefillAndSubmit: remaining)
            } else {
                store.openSideQuestion()
            }
            return
        case "terminal":
            store.openTerminal()
        case "new", "clear":
            composer.text = ""
            cursorUtf16Offset = 0
            composer.slashDirective = nil
            store.startNewSessionDraft()
        case "schedule":
            store.presentSheetSafely(.automations)
        case "context":
            store.presentSheetSafely(.sessionOverview)
        case "export":
            if let hid = store.selectedHostId, let aid = store.selectedAgentId, !store.isDraftNewSession {
                store.presentSheetSafely(.transcriptExport(hostId: hid, agentId: aid))
            } else {
                store.showToast(OrbitL10n.tr("Start an active session first to export"), isWarning: true)
            }
        case "settings", "skills", "mcp", "doctor", "learn":
            store.presentSheetSafely(.settings)
        default:
            let prefix = cmd.command.hasPrefix("/") ? cmd.command : "/\(cmd.command)"
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextText = remaining.isEmpty ? "\(prefix) " : "\(prefix) \(remaining)"
            composer.text = nextText
            cursorUtf16Offset = nextText.utf16.count
        }
        store.requestComposerFocus()
        store.hapticLight()
    }

    func executeMentionSelect(_ candidate: FfiMentionCandidate, key: MentionCacheKey) {
        let text = composer.text
        guard let currentKey = currentActiveMentionKey(),
              currentKey.sameScope(as: key),
              let cache = mentionCache,
              cache.key.sameScope(as: key),
              cache.candidates.contains(candidate),
              let range = OrbitTokenReplacementLogic.mentionRange(in: text, caretUTF16Offset: clampedCursorUtf16),
              let tokenRange = Range(range, in: text) else { return }
        let beforeAt = String(text[..<tokenRange.lowerBound])
        let afterToken = String(text[tokenRange.upperBound...])
        selectedAutocompleteIndex = nil

        func insertInlineToken(_ token: String, appendTrailingSpace: Bool = true) {
            let needsLeadingSpace = !beforeAt.isEmpty && !(beforeAt.last?.isWhitespace ?? true)
            let needsTrailingSpace = appendTrailingSpace
                && (afterToken.isEmpty || afterToken.first == " " || afterToken.first == "\t")
            let inserted = "\(needsLeadingSpace ? " " : "")\(token)\(needsTrailingSpace ? " " : "")"
            let trimmedAfter = appendTrailingSpace
                ? String(afterToken.drop(while: { $0 == " " || $0 == "\t" }))
                : afterToken
            composer.text = "\(beforeAt)\(inserted)\(trimmedAfter)"
            cursorUtf16Offset = beforeAt.utf16.count + inserted.utf16.count
            store.requestComposerFocus()
        }

        switch candidate.kind {
        case "file":
            let path = candidate.filePath.isEmpty ? candidate.key : candidate.filePath
            let token = path.contains("/")
                ? "@\(path)"
                : (candidate.tokenLabel.isEmpty ? "@\(candidate.title)" : candidate.tokenLabel)
            store.registerInlineMention(token: token, item: .file(path: path))
            insertInlineToken(token)
        case "git_diff":
            store.refreshGitReview()
            let token = candidate.tokenLabel.isEmpty ? "@working-diff" : candidate.tokenLabel
            store.registerInlineMention(token: token, item: .gitDiff(staged: false, label: candidate.title))
            insertInlineToken(token)
        case "staged":
            store.setGitStagedFilter(true)
            let token = candidate.tokenLabel.isEmpty ? "@staged-diff" : candidate.tokenLabel
            store.registerInlineMention(token: token, item: .gitDiff(staged: true, label: candidate.title))
            insertInlineToken(token)
        case "peer", "all", "workspace_peer", "folder", "web", "path_rule", "pr":
            let token = candidate.tokenLabel.isEmpty ? "@\(candidate.title)" : candidate.tokenLabel
            insertInlineToken(token)
        case "folder_hint", "web_hint":
            let token = candidate.tokenLabel.isEmpty ? "@\(candidate.title):" : candidate.tokenLabel
            insertInlineToken(token, appendTrailingSpace: false)
        case "terminal":
            if let snap = store.captureTerminalSnapshotText() {
                let token = candidate.tokenLabel.isEmpty ? "@terminal" : candidate.tokenLabel
                store.registerInlineMention(token: token, item: .terminalOutput(label: candidate.title, content: snap))
                insertInlineToken(token)
            } else {
                let collapsed = collapseStrippedToken(before: beforeAt, after: afterToken)
                composer.text = collapsed.text
                cursorUtf16Offset = collapsed.cursorUtf16
                store.requestComposerFocus()
                store.showToast(OrbitL10n.tr("No active terminal output yet"), isWarning: true)
            }
        default:
            break
        }
    }
}
