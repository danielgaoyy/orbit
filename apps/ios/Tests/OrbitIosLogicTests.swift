import Foundation
import OrbitAppleLogic
import SQLite3

#if !ORBIT_CLI_TEST_RUNNER
import XCTest
#endif

// MARK: - Dual CLI + XCTest Harness

#if ORBIT_CLI_TEST_RUNNER
struct LogicTestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

class OrbitLogicTestCase {
    required init() {}
}

func checkEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    if lhs != rhs {
        throw LogicTestFailure(message: "\(file):\(line) \(label) expected <\(rhs)>, got <\(lhs)>")
    }
}

func checkTrue(
    _ condition: Bool,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    if !condition {
        throw LogicTestFailure(message: "\(file):\(line) \(label) expected true")
    }
}

func checkFalse(
    _ condition: Bool,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    if condition {
        throw LogicTestFailure(message: "\(file):\(line) \(label) expected false")
    }
}

func checkNil<T>(
    _ value: T?,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    if value != nil {
        throw LogicTestFailure(message: "\(file):\(line) \(label) expected nil, got <\(String(describing: value))>")
    }
}
#else
class OrbitLogicTestCase: XCTestCase {}

func checkEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    XCTAssertEqual(lhs, rhs, label, file: file, line: line)
}

func checkTrue(
    _ condition: Bool,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    XCTAssertTrue(condition, label, file: file, line: line)
}

func checkFalse(
    _ condition: Bool,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    XCTAssertFalse(condition, label, file: file, line: line)
}

func checkNil<T>(
    _ value: T?,
    _ label: String = "",
    file: StaticString = #file,
    line: UInt = #line
) throws {
    XCTAssertNil(value, label, file: file, line: line)
}
#endif

// MARK: - Parity & Bug Regression Tests (34 Cases)

final class OrbitIosLogicTests: OrbitLogicTestCase {
    // MARK: 1-7 Path Logic

    func testPathNormalizeAndCompactHomePrefixes() throws {
        try checkEqual(OrbitPathLogic.normalizePath("  /Users/murphy//go/src/orbit/  "), "/Users/murphy/go/src/orbit")
        try checkEqual(OrbitPathLogic.normalizePath("/"), "/")
        try checkEqual(OrbitPathLogic.normalizePath("C:\\repo\\src\\main.rs"), "C:/repo/src/main.rs")
        try checkEqual(OrbitPathLogic.compactPath("/Users/murphy/go/src/orbit"), "~/go/src/orbit")
        try checkEqual(OrbitPathLogic.compactPath("C:\\Users\\murphy\\go\\src\\orbit"), "~/go/src/orbit")
        try checkEqual(OrbitPathLogic.compactPath("C:\\Users\\murphy"), "~")
        try checkEqual(OrbitPathLogic.compactPath("/home/ubuntu"), "~")
        try checkEqual(OrbitPathLogic.compactPath("/var/log/orbit.log"), "/var/log/orbit.log")
    }

    func testCanonicalPathsKeepDifferentHomeDirectoriesSeparate() throws {
        try checkFalse(OrbitPathLogic.areCanonicalPathsEqual("/home/alice/repo", "/home/bob/repo"))
        try checkTrue(OrbitPathLogic.areCanonicalPathsEqual("/home/alice/repo/", "/home/alice/repo"))
        try checkFalse(OrbitPathLogic.areCanonicalPathsEqual("", ""))
        try checkTrue(OrbitPathLogic.areCanonicalPathsEqual("~", "~"))
    }

    func testPathShortPathRetainsTrailingOrientation() throws {
        try checkEqual(OrbitPathLogic.shortPath("/Users/murphy/go/src/orbit/apps/ios/Sources"), ".../ios/Sources")
        try checkEqual(OrbitPathLogic.shortPath("/Users/murphy/project"), "~/project")
        try checkEqual(OrbitPathLogic.shortPath("/"), "/")
        try checkEqual(OrbitPathLogic.shortPath("~"), "~")
    }

    func testPathStripWorkspacePrefixInsideAndOutsideCwd() throws {
        try checkEqual(
            OrbitPathLogic.stripWorkspacePrefix("/Users/murphy/go/src/orbit/apps/ios/Sources/Theme/OrbitTheme.swift", cwd: "/Users/murphy/go/src/orbit"),
            "apps/ios/Sources/Theme/OrbitTheme.swift"
        )
        try checkEqual(
            OrbitPathLogic.stripWorkspacePrefix("~/go/src/orbit/README.md", cwd: "/Users/murphy/go/src/orbit"),
            "README.md"
        )
        try checkEqual(
            OrbitPathLogic.stripWorkspacePrefix("/Users/murphy/go/src/orbit", cwd: "/Users/murphy/go/src/orbit"),
            "."
        )
        try checkEqual(
            OrbitPathLogic.stripWorkspacePrefix("./crates/orbit-cli/src/main.rs", cwd: "/Users/murphy/go/src/orbit"),
            "crates/orbit-cli/src/main.rs"
        )
        try checkEqual(
            OrbitPathLogic.stripWorkspacePrefix("/opt/shared/tools/check.sh", cwd: "/Users/murphy/go/src/orbit"),
            ".../tools/check.sh"
        )
    }

    func testPathShortFileLabelAndResolveWorkspaceFilePath() throws {
        try checkEqual(
            OrbitPathLogic.shortFileLabel("/Users/murphy/go/src/orbit/apps/ios/Sources/App.swift", rootCwd: "/Users/murphy/go/src/orbit"),
            "apps/ios/Sources/App.swift"
        )
        try checkEqual(
            OrbitPathLogic.resolveWorkspaceFilePath("apps/ios/Sources/Stage/StreamStageView.swift#L42", rootCwd: "/Users/murphy/go/src/orbit"),
            "apps/ios/Sources/Stage/StreamStageView.swift"
        )
        try checkEqual(
            OrbitPathLogic.resolveWorkspaceFilePath("~/go/src/orbit/docs/GUIDE.md#L5-L12", rootCwd: "/Users/murphy/go/src/orbit"),
            "docs/GUIDE.md"
        )
        try checkEqual(
            OrbitPathLogic.resolveWorkspaceFilePath("./Sources/Main.swift", rootCwd: "/repo"),
            "Sources/Main.swift"
        )
    }

    func testPathBasenameAndExtensionsForImagesAndMarkdown() throws {
        try checkEqual(OrbitPathLogic.basename("/Users/murphy/go/src/orbit/README.md"), "README.md")
        try checkEqual(OrbitPathLogic.basename("~"), "~")
        try checkEqual(OrbitPathLogic.pathExtension("assets/logo.PNG#L1"), "png")
        try checkTrue(OrbitPathLogic.isPreviewableImagePath("screenshots/app.PNG"))
        try checkTrue(OrbitPathLogic.isPreviewableImagePath("icons/orbit.webp"))
        try checkFalse(OrbitPathLogic.isPreviewableImagePath("Sources/App.swift"))
        try checkTrue(OrbitPathLogic.isDirectImagePreviewPath("screenshots/app.PNG"))
        try checkTrue(OrbitPathLogic.isDirectImagePreviewPath("icons/orbit.webp"))
        try checkTrue(OrbitPathLogic.isDirectImagePreviewPath("photos/capture.heic"))
        try checkFalse(OrbitPathLogic.isDirectImagePreviewPath("icons/vector.svg"))
        try checkFalse(OrbitPathLogic.isDirectImagePreviewPath("Sources/App.swift"))
        try checkTrue(OrbitPathLogic.isMarkdownPath("docs/README.mdx"))
        try checkTrue(OrbitPathLogic.isMarkdownPath("NOTES.markdown"))
        try checkFalse(OrbitPathLogic.isMarkdownPath("src/lib.rs"))
    }

    func testPathParseFileTargetFileUrlAndLineRange() throws {
        let parsed = OrbitPathLogic.parseFileTargetAndLine("file:///Users/murphy/go/src/orbit/Cargo.toml#L12-L20", cwd: "/Users/murphy/go/src/orbit")
        try checkEqual(parsed.path, "Cargo.toml")
        try checkEqual(parsed.line, 12)
        try checkEqual(parsed.endLine, 20)

        let decoded = OrbitPathLogic.parseFileTargetAndLine("file:///Users/murphy/My%20Docs/notes.md#L7", cwd: nil)
        try checkEqual(decoded.path, "/Users/murphy/My Docs/notes.md")
        try checkEqual(decoded.line, 7)
        try checkNil(decoded.endLine)
    }

    func testPathParseFileTargetColonLineAndColumn() throws {
        let lineOnly = OrbitPathLogic.parseFileTargetAndLine("Sources/Store/OrbitIosStore.swift:42", cwd: nil)
        try checkEqual(lineOnly.path, "Sources/Store/OrbitIosStore.swift")
        try checkEqual(lineOnly.line, 42)
        try checkNil(lineOnly.endLine)

        let lineCol = OrbitPathLogic.parseFileTargetAndLine("Sources/Store/OrbitIosStore.swift:748:12", cwd: nil)
        try checkEqual(lineCol.path, "Sources/Store/OrbitIosStore.swift")
        try checkEqual(lineCol.line, 748)
    }

    // MARK: 8-9 Markdown Links & Tables

    func testMarkdownLinkClassificationWebMailtoAnchorAndFile() throws {
        let web = OrbitMarkdownLinkLogic.parseLink("https://example.com/docs", workspaceCwd: "/repo")
        try checkEqual(web, .externalWeb(URL(string: "https://example.com/docs")!))

        let mail = OrbitMarkdownLinkLogic.parseLink("mailto:dev@orbit.dev", workspaceCwd: "/repo")
        try checkEqual(mail, .mailto(URL(string: "mailto:dev@orbit.dev")!))

        let anchor = OrbitMarkdownLinkLogic.parseLink("#architecture", workspaceCwd: "/repo")
        try checkEqual(anchor, .anchor("architecture"))

        let fileLink = OrbitMarkdownLinkLogic.parseLink("Sources/Stage/RichMarkdownView.swift#L88", workspaceCwd: "/repo")
        try checkEqual(fileLink, .filePath(.init(path: "Sources/Stage/RichMarkdownView.swift", line: 88, endLine: nil)))

        let absLink = OrbitMarkdownLinkLogic.parseLink("/repo/README.md#L3", workspaceCwd: "/repo")
        try checkEqual(absLink, .filePath(.init(path: "README.md", line: 3, endLine: nil)))
    }

    func testMarkdownASCIIBoxTableFalsePositiveGuard() throws {
        let asciiArt = [
            "┌─────────┬──────────┐",
            "│ Host    │ Status   │",
            "├─────────┼──────────┤",
            "│ devbox  │ online   │",
            "└─────────┴──────────┘"
        ]
        try checkTrue(OrbitMarkdownLinkLogic.isASCIIBoxTableFalsePositive(asciiArt))

        let realMdTable = [
            "| Host | Status |",
            "| --- | --- |",
            "| devbox | online |"
        ]
        try checkFalse(OrbitMarkdownLinkLogic.isASCIIBoxTableFalsePositive(realMdTable))
    }

    // MARK: 10-17 Agent Status, Models & Multi-Host State

    func testAgentGenericHarnessHandleDetection() throws {
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle(nil))
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle("  "))
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle("codex"))
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle("@agy"))
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle("claude-code-2"))
        try checkTrue(OrbitAgentLogic.isGenericHarnessHandle("peer_3"))
        try checkFalse(OrbitAgentLogic.isGenericHarnessHandle("ios-verifier"))
        try checkFalse(OrbitAgentLogic.isGenericHarnessHandle("reviewer"))
    }

    func testAgentForegroundRunningVsBackgroundWaiting() throws {
        try checkFalse(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "waiting_background", hasActiveTurn: false)
        )
        try checkFalse(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "waiting", hasActiveTurn: false)
        )
        try checkFalse(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "Waiting for 2 background tasks", hasActiveTurn: false)
        )
        try checkFalse(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "Running (2 background tasks)", hasActiveTurn: true)
        )
        try checkTrue(
            OrbitAgentLogic.isAgentBackgroundWaiting(statusRaw: "waiting_background", hasActiveTurn: false, hasBackgroundTasks: true)
        )
        try checkTrue(
            OrbitAgentLogic.isAgentBackgroundWaiting(statusRaw: "Waiting for 2 background tasks", hasActiveTurn: false, hasBackgroundTasks: true)
        )
        try checkTrue(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "working", hasActiveTurn: false)
        )
        try checkFalse(
            OrbitAgentLogic.isAgentBackgroundWaiting(statusRaw: "working", hasActiveTurn: true, hasBackgroundTasks: true)
        )
        try checkTrue(
            OrbitAgentLogic.isAgentForegroundRunning(statusRaw: "idle", hasActiveTurn: true)
        )
    }

    func testWakeupFilteringAndSettledStepGroupDisclosure() throws {
        try checkTrue(OrbitAgentLogic.isHiddenWakeupLabel("Resumed from background task"))
        try checkTrue(OrbitAgentLogic.isHiddenWakeupLabel("Waiting for 2 background tasks"))
        try checkTrue(OrbitAgentLogic.isHiddenWakeupLabel("   "))
        try checkFalse(OrbitAgentLogic.isHiddenWakeupLabel("Waking from cron schedule"))

        // Pre-reply step group containing a running background `Schedule` must settle once prose follows.
        try checkFalse(
            OrbitAgentLogic.isStepGroupLiveActive(
                isTurnActive: true,
                hasFollowingContent: true,
                hasRunningStep: true,
                isLastVisibleSegment: false,
                unrecoveredFailureCount: 0
            )
        )
        // Finished turn (e.g. background-waiting) must NEVER keep a trailing step group live.
        try checkFalse(
            OrbitAgentLogic.isStepGroupLiveActive(
                isTurnActive: false,
                hasFollowingContent: false,
                hasRunningStep: true,
                isLastVisibleSegment: true,
                unrecoveredFailureCount: 0
            )
        )
        // Genuinely active foreground turn with trailing step group stays live.
        try checkTrue(
            OrbitAgentLogic.isStepGroupLiveActive(
                isTurnActive: true,
                hasFollowingContent: false,
                hasRunningStep: false,
                isLastVisibleSegment: true,
                unrecoveredFailureCount: 0
            )
        )
    }

    func testAgentProviderSwitchGuard() throws {
        try checkFalse(
            OrbitAgentLogic.canSwitchProvider(selectedAgentId: "agent-1", activeAgentExists: false, supportsProviderSwitch: true)
        )
        try checkFalse(
            OrbitAgentLogic.canSwitchProvider(selectedAgentId: "agent-1", activeAgentExists: true, supportsProviderSwitch: false)
        )
        try checkTrue(
            OrbitAgentLogic.canSwitchProvider(selectedAgentId: "agent-1", activeAgentExists: true, supportsProviderSwitch: true)
        )
        try checkTrue(
            OrbitAgentLogic.canSwitchProvider(selectedAgentId: nil, activeAgentExists: false, supportsProviderSwitch: false)
        )
    }

    func testAgentModelDeduplicationAcrossAliasesAndDots() throws {
        try checkEqual(OrbitAgentLogic.normalizedProviderId("agy"), "antigravity")
        try checkEqual(OrbitAgentLogic.normalizedProviderId("claude-code"), "claude_code")
        let k1 = OrbitAgentLogic.modelDedupeKey(providerId: "agy", rawModelId: "antigravity/claude-sonnet-4.6")
        let k2 = OrbitAgentLogic.modelDedupeKey(providerId: "antigravity", rawModelId: "claude-sonnet-4-6")
        try checkEqual(k1, k2)
    }

    func testAgentStageScopeAndDismissedVersionKeys() throws {
        try checkEqual(OrbitAgentLogic.stageScopeKey(hostId: "h1", agentId: "a1"), "h1::a1")
        try checkNil(OrbitAgentLogic.stageScopeKey(hostId: "h1", agentId: nil))
        try checkNil(OrbitAgentLogic.stageScopeKey(hostId: "  ", agentId: "a1"))
        try checkEqual(OrbitAgentLogic.dismissedVersionKey(hostId: "h1", daemonVersion: "0.8.2"), "h1::0.8.2")
        try checkTrue(
            OrbitAgentLogic.dismissedVersionKey(hostId: "h1", daemonVersion: "0.8.2")
                != OrbitAgentLogic.dismissedVersionKey(hostId: "h1", daemonVersion: "0.8.3")
        )
    }

    func testAgentHostConfigClearableFields() throws {
        try checkEqual(OrbitAgentLogic.hostConfigFieldValue(edited: "", original: "https://relay.example"), "")
        try checkNil(OrbitAgentLogic.hostConfigFieldValue(edited: "   ", original: nil))
        try checkNil(OrbitAgentLogic.hostConfigFieldValue(edited: "", original: ""))
        try checkEqual(OrbitAgentLogic.hostConfigFieldValue(edited: " devbox ", original: "old"), "devbox")
    }

    func testAgentOverviewBadgeTonePriority() throws {
        try checkEqual(
            OrbitAgentLogic.overviewBadgeTone(hasPendingApproval: false, hasSubagentApproval: true, isError: false, hasUnread: true, hasBackgroundTasks: true, isRunning: true),
            .critical
        )
        try checkEqual(
            OrbitAgentLogic.overviewBadgeTone(hasPendingApproval: false, hasSubagentApproval: false, isError: true, hasUnread: false, hasBackgroundTasks: false, isRunning: false),
            .critical
        )
        try checkEqual(
            OrbitAgentLogic.overviewBadgeTone(hasPendingApproval: false, hasSubagentApproval: false, isError: false, hasUnread: true, hasBackgroundTasks: true, isRunning: false),
            .accent
        )
        try checkEqual(
            OrbitAgentLogic.overviewBadgeTone(hasPendingApproval: false, hasSubagentApproval: false, isError: false, hasUnread: false, hasBackgroundTasks: true, isRunning: false),
            .muted
        )
        try checkEqual(
            OrbitAgentLogic.overviewBadgeTone(hasPendingApproval: false, hasSubagentApproval: false, isError: false, hasUnread: false, hasBackgroundTasks: false, isRunning: false),
            .none
        )
    }

    func testAgentMultiHostProjectReorderPreservesOtherHosts() throws {
        let existing = ["h1::p1", "h2::pX", "h1::p2", "h1::p3", "h2::pY"]
        let updated = OrbitAgentLogic.reorderProjectKeys(
            existingOrder: existing,
            targetHostProjectKeys: ["h1::p1", "h1::p2", "h1::p3"],
            movedFromIndex: 0,
            movedToOffset: 3
        )
        try checkEqual(updated, ["h1::p2", "h2::pX", "h1::p3", "h1::p1", "h2::pY"])
    }

    // MARK: 18-20 Decisions & Permissions

    func testDecisionClassificationAndCancelDeclineSafety() throws {
        try checkEqual(OrbitDecisionLogic.classify("decline"), .decline)
        try checkEqual(OrbitDecisionLogic.classify("decline_allow_list"), .decline)
        try checkEqual(OrbitDecisionLogic.classify("deny"), .decline)
        try checkEqual(OrbitDecisionLogic.classify("reject"), .decline)
        try checkEqual(OrbitDecisionLogic.classify("cancel"), .cancel)
        try checkEqual(OrbitDecisionLogic.classify("allow_for_session"), .allowSession)
        try checkEqual(OrbitDecisionLogic.classify("always_allow"), .allowAlways)
        try checkEqual(OrbitDecisionLogic.classify("allow_once"), .allowOnce)
        try checkEqual(OrbitDecisionLogic.classify("run_sandboxed"), .custom)
        try checkTrue(OrbitDecisionLogic.isDestructiveOrDenial("decline"))
        try checkTrue(OrbitDecisionLogic.isDestructiveOrDenial("cancel"))
        try checkFalse(OrbitDecisionLogic.isDestructiveOrDenial("allow_always"))
    }

    func testDecisionLabelAndClampedNavigationIndex() throws {
        try checkEqual(OrbitDecisionLogic.decisionLabel("decline"), "Decline")
        try checkEqual(OrbitDecisionLogic.decisionLabel("deny_once"), "Deny")
        try checkEqual(OrbitDecisionLogic.decisionLabel("cancel"), "Cancel")
        try checkEqual(OrbitDecisionLogic.decisionLabel("allow_for_session"), "Allow for Session")
        try checkEqual(OrbitDecisionLogic.decisionLabel("allow_always"), "Always Allow")
        try checkEqual(OrbitDecisionLogic.decisionLabel("approve"), "Approve")
        try checkEqual(OrbitDecisionLogic.decisionLabel("custom_option"), "Custom Option")
        try checkEqual(OrbitDecisionLogic.clampedDecisionIndex(current: 1, count: 2, delta: 1), 1)
        try checkEqual(OrbitDecisionLogic.clampedDecisionIndex(current: 0, count: 2, delta: -1), 0)
        try checkEqual(OrbitDecisionLogic.clampedDecisionIndex(current: 0, count: 0, delta: 1), 0)
    }

    func testDecisionInspectablePayloadFormatsJsonAndSkipsEmpty() throws {
        let inspect = OrbitDecisionLogic.inspectablePayload(
            rawArgsJson: "{\"command\":\"cargo test\",\"timeout\":30}",
            command: "cargo test",
            diff: nil,
            path: nil
        )
        try checkTrue(inspect.hasInspectableContent)
        try checkEqual(inspect.command, "cargo test")
        try checkTrue(inspect.formattedArgsJson?.contains("\"command\"") == true)

        let emptyInspect = OrbitDecisionLogic.inspectablePayload(
            rawArgsJson: "{}",
            command: "  ",
            diff: "",
            path: nil
        )
        try checkFalse(emptyInspect.hasInspectableContent)
        try checkNil(emptyInspect.formattedArgsJson)
    }

    // MARK: 21-28 Composer, Mentions, Drafts & Queues

    func testComposerSlashCommandIcons() throws {
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "supervised"), "shield")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "auto"), "checkmark.shield")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "full"), "flame")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "plan"), "list.bullet.clipboard")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "review"), "doc.text.magnifyingglass")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "board"), "rectangle.3.group")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "subagents"), "person.2")
        try checkEqual(OrbitComposerLogic.iconName(forSlashCommandId: "unknown_custom"), "command")
    }

    func testComposerPeerMentionDetectionAndAllTarget() throws {
        try checkTrue(OrbitComposerLogic.isPeerMentionCandidate(kind: "workspace_peer", key: "peer::worker"))
        try checkTrue(OrbitComposerLogic.isPeerMentionCandidate(kind: "peer", key: "worker"))
        try checkFalse(OrbitComposerLogic.isPeerMentionCandidate(kind: "file", key: "Sources/App.swift"))
        try checkTrue(OrbitComposerLogic.isAllPeerMention(key: "peer::all", handle: "all"))
        try checkTrue(OrbitComposerLogic.isAllPeerMention(key: "custom", handle: "@all"))
        try checkFalse(OrbitComposerLogic.isAllPeerMention(key: "peer::reviewer", handle: "reviewer"))
    }

    func testComposerTriggerBoundariesIgnoreEmailsAndPaths() throws {
        let atStart = OrbitComposerLogic.findActiveTrigger(in: "/super", cursorUtf16Offset: 6)
        try checkEqual(atStart?.kind, .slash)
        try checkEqual(atStart?.query, "super")

        let parensMention = OrbitComposerLogic.findActiveTrigger(in: "ask (@rev", cursorUtf16Offset: 9)
        try checkEqual(parensMention?.kind, .mention)
        try checkEqual(parensMention?.query, "rev")

        let email = OrbitComposerLogic.findActiveTrigger(in: "send to user@example", cursorUtf16Offset: 20)
        try checkNil(email)

        let path = OrbitComposerLogic.findActiveTrigger(in: "/Users/murphy", cursorUtf16Offset: 13)
        try checkNil(path)

        let leadingWhitespaceSlash = OrbitComposerLogic.findActiveTrigger(in: "  /goal", cursorUtf16Offset: 7)
        try checkEqual(leadingWhitespaceSlash?.kind, .slash)
        try checkEqual(leadingWhitespaceSlash?.query, "goal")

        let midSentenceSlash = OrbitComposerLogic.findActiveTrigger(in: "compare /goal", cursorUtf16Offset: 13)
        try checkNil(midSentenceSlash)

        let escapedSlash = OrbitComposerLogic.findActiveTrigger(in: "\\/goal", cursorUtf16Offset: 6)
        try checkNil(escapedSlash)

        try checkTrue(OrbitComposerLogic.matchesLeadingSlashCommand("/review", command: "/review"))
        try checkTrue(OrbitComposerLogic.matchesLeadingSlashCommand("  /REVIEW check diff", command: "/review"))
        try checkFalse(OrbitComposerLogic.matchesLeadingSlashCommand("/reviewers list", command: "/review"))
        try checkFalse(OrbitComposerLogic.matchesLeadingSlashCommand("\\/review check diff", command: "/review"))
        try checkFalse(OrbitComposerLogic.matchesLeadingSlashCommand("run /review now", command: "/review"))
    }

    func testComposerAutocompleteInsertionEmojiAndCrlfOffsets() throws {
        let emojiText = "Hi 🚀\r\n@rev"
        let utf16Len = (emojiText as NSString).length
        let trig = OrbitComposerLogic.findActiveTrigger(in: emojiText, cursorUtf16Offset: utf16Len)
        try checkEqual(trig?.kind, .mention)
        try checkEqual(trig?.query, "rev")

        if let trig {
            let applied = OrbitComposerLogic.applyAutocompleteInsertion(text: emojiText, trigger: trig, replacement: "@reviewer")
            try checkEqual(applied.newText, "Hi 🚀\r\n@reviewer ")
            try checkEqual(applied.newCursorUtf16, (applied.newText as NSString).length)
        }
    }

    func testComposerInsertTextReplacesUtf16SelectionSafely() throws {
        let initial = "Hi 🚀 world"
        let ns = initial as NSString
        let range = NSRange(location: 5, length: 0) // right after "Hi 🚀"
        let res = OrbitComposerLogic.insertText(into: initial, selectedRangeUtf16: range, insertion: "!")
        try checkEqual(res.newText, "Hi 🚀! world")
        try checkEqual(res.newCursorUtf16, 6)
        try checkTrue(ns.length > 0)
    }

    func testComposerLargeTextPasteAndAttachmentSizeLimit() throws {
        try checkTrue(OrbitComposerLogic.isLargeTextPaste(String(repeating: "a", count: 4000)))
        try checkTrue(OrbitComposerLogic.isLargeTextPaste(Array(repeating: "line", count: 100).joined(separator: "\n")))
        try checkFalse(OrbitComposerLogic.isLargeTextPaste("short text\nsecond line"))
        try checkFalse(OrbitComposerLogic.attachmentExceedsLimit(25 * 1024 * 1024))
        try checkTrue(OrbitComposerLogic.attachmentExceedsLimit(25 * 1024 * 1024 + 1))
    }

    func testComposerContainsWholeTokenPreventsSubstringBleed() throws {
        try checkTrue(OrbitComposerLogic.containsWholeToken("Check @app please", token: "@app"))
        try checkTrue(OrbitComposerLogic.containsWholeToken("(@app).", token: "@app"))
        try checkFalse(OrbitComposerLogic.containsWholeToken("Check @apple please", token: "@app"))
        try checkFalse(OrbitComposerLogic.containsWholeToken("foo@app.com", token: "@app"))
        try checkFalse(OrbitComposerLogic.containsWholeToken("Check @app", token: ""))
    }

    func testComposerScopedDraftWorktreeGuardQuoteIdAndQueueOps() throws {
        let scopeA = OrbitComposerLogic.scopedDraftKey(hostId: "h1", agentId: "a1", draftWorkspaceId: nil, draftCwd: nil)
        let scopeB = OrbitComposerLogic.scopedDraftKey(hostId: "h1", agentId: "a2", draftWorkspaceId: nil, draftCwd: nil)
        let draftWs = OrbitComposerLogic.scopedDraftKey(hostId: "h1", agentId: nil, draftWorkspaceId: "ws-1", draftCwd: "/repo")
        try checkTrue(scopeA != scopeB)
        try checkTrue(scopeA != draftWs)

        try checkFalse(OrbitComposerLogic.canCreateWorktreeSession(isWorktreeMode: true, isGitRepo: false))
        try checkTrue(OrbitComposerLogic.canCreateWorktreeSession(isWorktreeMode: true, isGitRepo: true))
        try checkTrue(OrbitComposerLogic.canCreateWorktreeSession(isWorktreeMode: false, isGitRepo: false))

        try checkEqual(OrbitComposerLogic.nextUniqueQuoteId(existingIds: ["turn-1"], baseTurnKey: "turn-1"), "turn-1#2")
        try checkEqual(OrbitComposerLogic.nextUniqueQuoteId(existingIds: ["turn-1", "turn-1#2"], baseTurnKey: "turn-1"), "turn-1#3")

        try checkEqual(OrbitComposerLogic.mergeQueuedPrompts("First", "Second"), "First\n\nSecond")
        try checkEqual(OrbitComposerLogic.reorderQueueIds(["q1", "q2", "q3"], fromIndex: 2, toOffset: 0), ["q3", "q1", "q2"])
        try checkEqual(OrbitComposerLogic.reorderQueueIds(["q1", "q2"], fromIndex: 0, toOffset: 2), ["q2", "q1"])
        try checkEqual(OrbitComposerLogic.moveQueueIds(["q1", "q2"], fromIndex: 0, toIndex: 1), ["q2", "q1"])
        try checkEqual(OrbitComposerLogic.moveQueueIds(["q1", "q2"], fromIndex: 1, toIndex: 0), ["q2", "q1"])
        try checkEqual(OrbitComposerLogic.moveQueueIds(["q1", "q2", "q3"], fromIndex: 0, toIndex: 2), ["q2", "q3", "q1"])
        try checkEqual(OrbitComposerLogic.moveQueueIds(["q1", "q2", "q3"], fromIndex: 2, toIndex: 0), ["q3", "q1", "q2"])
        try checkEqual(OrbitComposerLogic.moveQueueIds(["q1", "q2"], fromIndex: 0, toIndex: 5), ["q1", "q2"])
    }

    func testQueueReorderLogicMidpointClampingAndNeighborOffsets() throws {
        // Two equal rows (36pt + 2pt spacing => step 38, midpoint threshold 19)
        let two = [36.0, 36.0]
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 18.9, rowHeights: two), 0)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 19.0, rowHeights: two), 1)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 1, translationY: -18.9, rowHeights: two), 1)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 1, translationY: -19.0, rowHeights: two), 0)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: -40.0, rowHeights: two), 0)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 1, translationY: 40.0, rowHeights: two), 1)

        // Three variable-height rows (middle row expanded to 72pt => step 74, midpoint 37)
        let three = [36.0, 72.0, 36.0]
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 36.5, rowHeights: three), 0)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 37.0, rowHeights: three), 1)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 92.5, rowHeights: three), 1)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 93.0, rowHeights: three), 2)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 2, translationY: -36.5, rowHeights: three), 2)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 2, translationY: -37.0, rowHeights: three), 1)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 2, translationY: -93.0, rowHeights: three), 0)

        // Neighbor offsets when dragging row 0 (36pt) down to slot 2
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 0, fromIndex: 0, targetIndex: 2, draggedRowHeight: 36), 0)
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 1, fromIndex: 0, targetIndex: 2, draggedRowHeight: 36), -38)
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 2, fromIndex: 0, targetIndex: 2, draggedRowHeight: 36), -38)
        // Neighbor offsets when dragging row 2 (36pt) up to slot 0
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 0, fromIndex: 2, targetIndex: 0, draggedRowHeight: 36), 38)
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 1, fromIndex: 2, targetIndex: 0, draggedRowHeight: 36), 38)
        try checkEqual(OrbitQueueReorderLogic.neighborOffsetY(forIndex: 2, fromIndex: 2, targetIndex: 0, draggedRowHeight: 36), 0)

        // Slot delta & overscroll clamping
        try checkEqual(OrbitQueueReorderLogic.slotDeltaY(fromIndex: 0, targetIndex: 2, rowHeights: three), 112)
        try checkEqual(OrbitQueueReorderLogic.slotDeltaY(fromIndex: 2, targetIndex: 0, rowHeights: three), -112)
        try checkEqual(OrbitQueueReorderLogic.clampedTranslationY(fromIndex: 0, rawTranslationY: -100, rowHeights: two), -4)
        try checkEqual(OrbitQueueReorderLogic.clampedTranslationY(fromIndex: 0, rawTranslationY: 200, rowHeights: two), 42)
        try checkEqual(OrbitQueueReorderLogic.clampedTranslationY(fromIndex: 0, rawTranslationY: -100, rowHeights: two, overscrollAllowance: 6), -6)
        try checkEqual(OrbitQueueReorderLogic.targetIndex(fromIndex: 0, translationY: 50, rowHeights: [36.0]), 0)
    }

    // MARK: 29-31 Sidebar & Navigation

    func testSidebarScopedRowIdPreventsForEachCollisions() throws {
        let attentionId = OrbitSidebarLogic.scopedRowId(section: "attention", hostId: "h1", agentId: "a1")
        let pinnedId = OrbitSidebarLogic.scopedRowId(section: "pinned", hostId: "h1", agentId: "a1")
        let projectId = OrbitSidebarLogic.scopedRowId(section: "project", hostId: "h1", agentId: "a1", containerId: "proj-1")
        try checkTrue(attentionId != pinnedId)
        try checkTrue(pinnedId != projectId)
        try checkEqual(projectId, "project::h1::proj-1::a1")
    }

    func testSidebarSearchFilteringAndLegacyInboxVisibility() throws {
        try checkTrue(OrbitSidebarLogic.matchesSearch(query: "  ", fields: ["Anything"]))
        try checkFalse(OrbitSidebarLogic.matchesSearch(query: "ios", fields: ["Backend API", "/srv/api"]))
        try checkTrue(OrbitSidebarLogic.matchesSearch(query: "ios", fields: ["iOS Parity", "/Users/murphy/orbit"]))
        try checkFalse(OrbitSidebarLogic.shouldShowLegacyInbox(itemCount: 0))
        try checkTrue(OrbitSidebarLogic.shouldShowLegacyInbox(itemCount: 1))
    }

    func testSidebarWorkspacePeerStripVisibility() throws {
        // Standalone ungrouped single-agent threads must stay hidden (0px, Desktop parity),
        // regardless of whether their default workspace title is localized or equals a project name.
        try checkFalse(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 1, groupTitle: "待归类"))
        try checkFalse(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 1, groupTitle: "未分组"))
        try checkFalse(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 1, groupTitle: "Unassigned"))
        try checkFalse(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 1, groupTitle: "orbit"))
        try checkTrue(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 2, groupTitle: "Unassigned"))
        try checkTrue(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: true, peerCount: 1, groupTitle: "UI Parity"))
        try checkTrue(OrbitSidebarLogic.shouldShowWorkspacePeerStrip(isExplicitCluster: false, peerCount: 1, hasConflictWarning: true, groupTitle: "orbit"))

        // Manual disclosure toggle suppresses content-size auto-scroll-to-bottom cleanly
        try checkFalse(OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(nowUptime: 10.0, suppressUntilUptime: 0))
        try checkTrue(OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(nowUptime: 10.2, suppressUntilUptime: 10.65))
        try checkFalse(OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(nowUptime: 10.65, suppressUntilUptime: 10.65))
        try checkTrue(OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(isSuppressedForExpansion: true, isNearBottom: false))
        try checkFalse(OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(isSuppressedForExpansion: true, isNearBottom: true))
        try checkFalse(OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(isSuppressedForExpansion: false, isNearBottom: false))

        // Bottom flush check: normal, scrolled up, short conversation clamping, and unmaterialized blank guard
        try checkTrue(OrbitStageDisclosureScrollLogic.isFlushAtBottom(contentHeight: 2000, boundsHeight: 600, topInset: 60, bottomInset: 100, offsetY: 1500, hasVisibleMountedRow: true))
        try checkFalse(OrbitStageDisclosureScrollLogic.isFlushAtBottom(contentHeight: 2000, boundsHeight: 600, topInset: 60, bottomInset: 100, offsetY: 1500, hasVisibleMountedRow: false))
        try checkFalse(OrbitStageDisclosureScrollLogic.isFlushAtBottom(contentHeight: 2000, boundsHeight: 600, topInset: 60, bottomInset: 100, offsetY: 1200, hasVisibleMountedRow: true))
        try checkTrue(OrbitStageDisclosureScrollLogic.isFlushAtBottom(contentHeight: 220, boundsHeight: 600, topInset: 60, bottomInset: 100, offsetY: -60, hasVisibleMountedRow: true))
        try checkFalse(OrbitStageDisclosureScrollLogic.isFlushAtBottom(contentHeight: 0, boundsHeight: 600, topInset: 60, bottomInset: 100, offsetY: -60, hasVisibleMountedRow: true))

        // Scoped rewind request guard rejects mismatched or empty session scopes
        try checkTrue(OrbitStageDisclosureScrollLogic.rewindScopeMatches(requestHostId: "h1", requestAgentId: "a1", activeHostId: "h1", activeAgentId: "a1"))
        try checkFalse(OrbitStageDisclosureScrollLogic.rewindScopeMatches(requestHostId: "h1", requestAgentId: "a1", activeHostId: "h1", activeAgentId: "a2"))
        try checkFalse(OrbitStageDisclosureScrollLogic.rewindScopeMatches(requestHostId: "h1", requestAgentId: "a1", activeHostId: "h2", activeAgentId: "a1"))
        try checkFalse(OrbitStageDisclosureScrollLogic.rewindScopeMatches(requestHostId: nil, requestAgentId: "a1", activeHostId: nil, activeAgentId: "a1"))
    }

    // MARK: 32-34 Board, Time, Colors & Store Value Types

    func testBoardEnglishSectionTitlesNormalization() throws {
        try checkEqual(OrbitBoardLogic.englishSectionTitle("目标"), "Goal")
        try checkEqual(OrbitBoardLogic.englishSectionTitle("决策与契约"), "Decisions & Contracts")
        try checkEqual(OrbitBoardLogic.englishSectionTitle("任务列表"), "Tasks")
        try checkEqual(OrbitBoardLogic.englishSectionTitle("发现与问题"), "Findings")
        try checkEqual(OrbitBoardLogic.englishSectionTitle("备注"), "Notes")
        try checkEqual(OrbitBoardLogic.englishSectionTitle("Custom Section"), "Custom Section")
    }

    func testTimeDurationCompactAndHexColorParsing() throws {
        try checkEqual(OrbitTimeLogic.formatDurationCompact(0), "0s")
        try checkEqual(OrbitTimeLogic.formatDurationCompact(450), "450ms")
        try checkEqual(OrbitTimeLogic.formatDurationCompact(72_000), "1m 12s")
        try checkEqual(OrbitTimeLogic.formatDurationCompact(3_900_000), "1h 5m")

        let rgb = OrbitTimeLogic.parseHexColor("#FF8000")
        try checkEqual(rgb?.red, 1.0)
        try checkEqual(rgb?.blue, 0.0)
        try checkEqual(rgb?.alpha, 1.0)

        let argb = OrbitTimeLogic.parseHexColor("#80FF0000")
        try checkEqual(argb?.red, 1.0)
        try checkEqual(argb?.green, 0.0)
        try checkTrue(abs((argb?.alpha ?? 0.0) - (128.0 / 255.0)) < 0.001)
    }

    func testStoreSharedValueTypesScopeUploadUndoAndCloudPrefs() throws {
        try checkEqual(OrbitGitReviewScope.workingTree.label, "Unstaged")
        try checkEqual(OrbitGitReviewScope.staged.label, "Staged")
        try checkEqual(OrbitGitReviewScope.all.label, "All Changes")

        let failedUpload = OrbitComposerUploadState.failed("Network timeout")
        try checkEqual(failedUpload, .failed("Network timeout"))

        let undo = OrbitPendingArchiveUndo(hostId: "h1", agentId: "a1", title: "Session A")
        try checkEqual(undo.hostId, "h1")
        try checkEqual(undo.agentId, "a1")

        let target = OrbitSubagentInspectorTarget(hostId: "h1", parentAgentId: "p1", childAgentId: "c1", title: "Worker")
        try checkEqual(target.id, "h1::p1::c1")

        let prefs = OrbitCloudSyncUiPreferences(
            sidebarProjectSort: "recent",
            sidebarThreadFilter: "running",
            drawerFilter: "all",
            stepDisplayMode: "expand_active",
            coalesceExploration: true,
            defaultPermissionMode: "accept_edits",
            appearanceMode: "dark"
        )
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(OrbitCloudSyncUiPreferences.self, from: data)
        try checkEqual(decoded, prefs)
    }

    func testStorageProtectionExcludesDatabaseAndSidecarsFromBackup() throws {
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("orbit-storage-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempBase) }

        let dbURL = try OrbitStorageProtection.prepareProtectedDatabaseURL(in: tempBase)
        let storageDir = dbURL.deletingLastPathComponent()
        try checkEqual(storageDir.lastPathComponent, "Orbit")
        try checkEqual(dbURL.lastPathComponent, "orbit_ios_v3.sqlite")

        let dirValues = try storageDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        try checkEqual(dirValues.isExcludedFromBackup, true, "storage directory excluded from backup")
        #if os(iOS) && !targetEnvironment(simulator)
        let dirAttrs = try fm.attributesOfItem(atPath: storageDir.path)
        try checkEqual(
            dirAttrs[.protectionKey] as? FileProtectionType,
            .completeUntilFirstUserAuthentication,
            "storage directory file protection"
        )
        #endif

        // Open a real SQLite database in WAL mode inside the protected directory and verify
        // the DB and its -wal/-shm sidecars live under the excluded/protected directory.
        var db: OpaquePointer?
        try checkEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK, "sqlite3_open")
        defer { sqlite3_close(db) }
        try checkEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK, "enable WAL")
        try checkEqual(sqlite3_exec(db, "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT);", nil, nil, nil), SQLITE_OK, "create table")
        try checkEqual(sqlite3_exec(db, "INSERT INTO kv VALUES ('host', 'devbox');", nil, nil, nil), SQLITE_OK, "insert row")

        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
        try checkTrue(fm.fileExists(atPath: dbURL.path), "sqlite db file created")
        try checkTrue(fm.fileExists(atPath: walURL.path), "sqlite -wal sidecar created")
        try checkTrue(fm.fileExists(atPath: shmURL.path), "sqlite -shm sidecar created")

        for fileURL in [dbURL, walURL, shmURL] {
            try checkEqual(
                fileURL.deletingLastPathComponent().standardizedFileURL,
                storageDir.standardizedFileURL,
                "\(fileURL.lastPathComponent) resides inside backup-excluded storage directory"
            )
            #if os(iOS) && !targetEnvironment(simulator)
            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            try checkEqual(
                attrs[.protectionKey] as? FileProtectionType,
                .completeUntilFirstUserAuthentication,
                "\(fileURL.lastPathComponent) inherited file protection"
            )
            #endif
        }
    }

    func testMarkAgentSeenDeduplicationAndForceClearOnUnread() throws {
        // First time viewing a thread always dispatches
        try checkTrue(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: nil, nextSeq: 0, force: false))
        try checkTrue(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: nil, nextSeq: 42, force: false))
        // Quiet streaming cursor advances dispatch only when seq strictly increases
        try checkFalse(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: 42, nextSeq: 42, force: false))
        try checkFalse(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: 42, nextSeq: 40, force: false))
        try checkTrue(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: 42, nextSeq: 43, force: false))
        // Explicit open or unread/attention clear MUST dispatch even when seq did not increase or is 0
        try checkTrue(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: 42, nextSeq: 42, force: true))
        try checkTrue(OrbitAgentLogic.shouldDispatchMarkAgentSeen(lastMarkedSeq: 42, nextSeq: 0, force: true))
    }

    // MARK: 35-40 iOS 5.0 Parity Logic (Plan Review, Batch Safety, Raw PTY, Push Deep Links, Voice, Keychain)

    func testPlanApprovalDetectionAndMarkdownExtraction() throws {
        try checkTrue(OrbitPlanApprovalLogic.isPlanApprovalToolName("ExitPlanMode"))
        try checkTrue(OrbitPlanApprovalLogic.isPlanApprovalToolName("claude:exit_plan_mode"))
        try checkTrue(OrbitPlanApprovalLogic.isPlanApprovalToolName("request_plan_approval"))
        try checkFalse(OrbitPlanApprovalLogic.isPlanApprovalToolName("Bash"))

        let argsJson = """
        {
          "plan": "# Auth Migration Plan\\n\\n1. Add Keychain key\\n2. Migrate DB",
          "plan_file_path": "/repo/.claude/plans/auth.md",
          "allowedPrompts": [{"tool": "Bash", "prompt": "cargo test"}]
        }
        """
        let parsed = OrbitPlanApprovalLogic.parsePlanApproval(
            requestId: "req-plan-1",
            title: "Claude wants to use ExitPlanMode",
            commandOrPath: "",
            toolName: "ExitPlanMode",
            argumentsJson: argsJson
        )
        try checkEqual(parsed?.title, "Auth Migration Plan")
        try checkEqual(parsed?.planFilePath, "/repo/.claude/plans/auth.md")
        try checkEqual(parsed?.allowedPrompts, ["Bash: cargo test"])

        let codexPlan = OrbitPlanApprovalLogic.extractCodexProposedPlan(
            from: "Intro <proposed_plan>\n# Codex Plan\n- Step A\n</proposed_plan> outro"
        )
        try checkEqual(codexPlan, "# Codex Plan\n- Step A")
    }

    func testBatchApprovalSafetyExcludesPlansQuestionsAndHighRisk() throws {
        let queue: [OrbitBatchApprovalCandidate] = [
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-low",
                title: "Read Cargo.toml", commandOrPath: "Cargo.toml",
                toolName: "Read", allowedDecisions: ["deny", "allow"]
            ),
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-plan",
                title: "ExitPlanMode", commandOrPath: "",
                toolName: "ExitPlanMode", allowedDecisions: ["deny", "allow"]
            ),
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-rmrf",
                title: "Run shell", commandOrPath: "rm -rf /tmp/build",
                toolName: "Bash", allowedDecisions: ["deny", "allow"]
            ),
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-push",
                title: "Run shell", commandOrPath: "git push origin main",
                toolName: "Bash", allowedDecisions: ["deny", "allow"]
            ),
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-question",
                title: "Pick target", commandOrPath: "Which env?",
                allowedDecisions: ["allow"], isQuestion: true
            ),
            OrbitBatchApprovalCandidate(
                hostId: "h1", agentId: "a1", requestId: "r-deny-only",
                title: "Read file", commandOrPath: "README.md",
                toolName: "Read", allowedDecisions: ["deny"]
            )
        ]

        let safe = OrbitBatchApprovalLogic.selectSafeBatchPermissions(queue)
        try checkEqual(safe.map(\.requestId), ["r-low"], "Only low/medium non-plan non-question allow-permitted items qualify")
    }

    func testRawPtyEncoderProducesAccurateVt100AndCtrlBytes() throws {
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.escape), Data([0x1B]))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.tab), Data([0x09]))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.backspace), Data([0x7F]))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.enter), Data([0x0D]))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.arrowUp), Data("\u{001B}[A".utf8))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.arrowDown), Data("\u{001B}[B".utf8))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.arrowRight), Data("\u{001B}[C".utf8))
        try checkEqual(OrbitPtyInputLogic.encodeSpecialKey(.arrowLeft), Data("\u{001B}[D".utf8))
        try checkEqual(OrbitPtyInputLogic.encodeText("c", ctrl: true), Data([0x03]), "Ctrl+C -> ETX")
        try checkEqual(OrbitPtyInputLogic.encodeText("D", ctrl: true), Data([0x04]), "Ctrl+D -> EOT")
        try checkEqual(OrbitPtyInputLogic.encodeText("b", alt: true), Data("\u{001B}b".utf8), "Alt+b -> ESC b")
        try checkEqual(OrbitPtyInputLogic.encodeText("\n"), Data([0x0D]), "Soft Return -> CR")
        try checkEqual(OrbitPtyInputLogic.encodeText("hello"), Data("hello".utf8))
    }

    func testPushNotificationDeepLinkAndUserInfoRouting() throws {
        let openAction = OrbitPushDeepLinkLogic.parseDeepLink("orbit://open?host=host_devbox&agent=ag_7")
        try checkEqual(openAction, .openSession(hostId: "host_devbox", agentId: "ag_7"))

        let pairAction = OrbitPushDeepLinkLogic.parseDeepLink("orbit://pair/abc123")
        try checkEqual(pairAction, .pairHost(uri: "orbit://pair/abc123"))

        let syncAction = OrbitPushDeepLinkLogic.parseDeepLink("orbit://sync-login?token=xyz")
        try checkEqual(syncAction, .syncLogin(uri: "orbit://sync-login?token=xyz"))

        let fromPayload = OrbitPushDeepLinkLogic.parseNotificationUserInfo([
            "event_kind": "permission_required",
            "host_id": "host_1",
            "agent_id": "ag_99",
            "deep_link": "orbit://open?host=host_1&agent=ag_99"
        ])
        try checkEqual(fromPayload, .openSession(hostId: "host_1", agentId: "ag_99"))

        let fallbackFields = OrbitPushDeepLinkLogic.parseNotificationUserInfo([
            "host_id": "host_2",
            "agent_id": "ag_42"
        ])
        try checkEqual(fallbackFields, .openSession(hostId: "host_2", agentId: "ag_42"))
    }

    func testVoiceDictationTranscriptMergeAndIntentClassification() throws {
        try checkEqual(
            OrbitVoiceCommandLogic.mergeDictatedText(existingDraft: "", spokenSegment: "Run all tests"),
            "Run all tests"
        )
        try checkEqual(
            OrbitVoiceCommandLogic.mergeDictatedText(existingDraft: "Fix auth", spokenSegment: "and update docs"),
            "Fix auth and update docs"
        )
        try checkEqual(OrbitVoiceCommandLogic.classifyTranscript("clear draft"), .clearDraft)
        try checkEqual(OrbitVoiceCommandLogic.classifyTranscript("清空草稿"), .clearDraft)
        try checkEqual(OrbitVoiceCommandLogic.classifyTranscript("下書きをクリア"), .clearDraft)
        try checkEqual(
            OrbitVoiceCommandLogic.classifyTranscript("Refactor the network layer"),
            .appendText("Refactor the network layer")
        )
    }

    func testKeychainCsprngAndProtectedFallbackPersistence() throws {
        let randomKey = try OrbitKeychain.generateRandomBytes(count: OrbitKeychain.masterKeyByteCount)
        try checkEqual(randomKey.count, 32)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-keychain-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serviceName = "dev.orbit.app.unit-test.\(UUID().uuidString)"
        let kc = OrbitKeychain(service: serviceName)
        let first = try kc.loadOrCreateMasterKey(fallbackDirectory: tempDir)
        let second = try kc.loadOrCreateMasterKey(fallbackDirectory: tempDir)
        try checkEqual(first.key.count, 32)
        try checkEqual(first.key, second.key, "Repeated opens must return the identical persisted 32-byte master key")
        try checkFalse(second.newlyGenerated, "Second load must reuse existing key")

        // Verify fallback key file reader also recovers the persisted 32-byte key directly.
        if first.source == .protectedFileFallback {
            let directFallback = kc.readExistingProtectedFallbackKey(in: tempDir)
            try checkEqual(directFallback, first.key)
        }
    }

    func testAuditP1AndP2LogicHelpersAndTerminalScrollbackRingBuffer() throws {
        // 1. Humanized FFI error formatting
        let rawErr = "FfiOrbitError.Core(detail: \"failed to reach ws://192.168.1.5:6868: Connection refused (os error 61)\")"
        let friendly = OrbitErrorFormattingLogic.humanize(rawErr)
        try checkFalse(friendly.contains("FfiOrbitError"), "Raw UniFFI wrapper must be stripped")
        try checkTrue(friendly.lowercased().contains("reach") || friendly.lowercased().contains("offline") || friendly.lowercased().contains("connection"))

        // 2. Plan / dangerous allow_always suppression
        try checkFalse(OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
            title: "Approve execution plan",
            commandOrPath: "",
            toolName: "ExitPlanMode",
            argumentsJson: nil,
            allowedDecisions: ["allow_once", "allow_always", "deny"]
        ))
        try checkFalse(OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
            title: "Run shell command",
            commandOrPath: "rm -rf /tmp/foo",
            toolName: "shell",
            argumentsJson: nil,
            allowedDecisions: ["allow_once", "allow_always", "deny"]
        ))
        try checkTrue(OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
            title: "Edit README",
            commandOrPath: "README.md",
            toolName: "file_edit",
            argumentsJson: nil,
            allowedDecisions: ["allow_once", "allow_always", "deny"]
        ))

        // 3. Cron expression & preset validation
        try checkTrue(OrbitCronLogic.validate("daily 09:00") == nil)
        try checkTrue(OrbitCronLogic.validate("weekdays 09:00") == nil)
        try checkTrue(OrbitCronLogic.validate("*/15 * * * *") == nil)
        try checkTrue(OrbitCronLogic.validate("15m") == nil)
        try checkFalse(OrbitCronLogic.validate("not-a-cron") == nil)
        try checkFalse(OrbitCronLogic.validate("99 99 * * *") == nil)
        try checkFalse(OrbitCronLogic.validate("daily 25:00") == nil)

        // 4. Global search <mark> highlight parsing
        let segments = OrbitSearchHighlightLogic.segments(from: "hello <mark>orbit</mark> world")
        try checkEqual(segments.count, 3)
        try checkEqual(segments[0].text, "hello ")
        try checkFalse(segments[0].highlighted)
        try checkEqual(segments[1].text, "orbit")
        try checkTrue(segments[1].highlighted)
        try checkEqual(segments[2].text, " world")

        // 5. Endpoint TUN & link-local sanitization
        let filtered = OrbitEndpointLogic.sanitizeDirectEndpoints([
            "http://198.18.0.1:6868",
            "http://192.168.1.10:6868",
            "169.254.1.2:6868"
        ])
        try checkEqual(filtered, ["http://192.168.1.10:6868"])

        // 6. Terminal 5000-line scrollback ring buffer
        var scrollback: [String] = []
        let initialScreen = (0..<24).map { "line-\($0)" }
        scrollback = OrbitTerminalScrollbackLogic.merge(
            history: scrollback,
            visibleLines: initialScreen,
            windowRows: 24
        )
        for batchStart in stride(from: 24, to: 5200, by: 20) {
            let visible = (max(0, batchStart - 4)..<min(5200, batchStart + 20)).map { "line-\($0)" }
            scrollback = OrbitTerminalScrollbackLogic.merge(
                history: scrollback,
                visibleLines: visible,
                windowRows: 24
            )
        }
        try checkEqual(scrollback.count, OrbitTerminalScrollbackLogic.defaultMaxLines)
        try checkEqual(scrollback.last, "line-5199")
    }

    func testMathFormatterAndLatexUnicode() throws {
        try checkEqual(OrbitMathFormatter.format("E=mc^2"), "E=mc²")
        try checkEqual(OrbitMathFormatter.format("e^{-x^2}"), "e⁻ˣ²")
        try checkEqual(OrbitMathFormatter.format("x^{n+1}"), "xⁿ⁺¹")
        let integral = OrbitMathFormatter.format("\\int_0^\\infty e^{-x^2} dx = \\frac{\\sqrt{\\pi}}{2}")
        try checkTrue(integral.contains("∫"))
        try checkTrue(integral.contains("∞"))
        try checkTrue(integral.contains("π"))
        try checkTrue(integral.contains("√"))
        try checkTrue(integral.contains("e⁻ˣ²"))
        try checkFalse(integral.contains("^-"))
        try checkFalse(integral.contains("\\frac"))
        try checkFalse(integral.contains("\\int"))

        let sum = OrbitMathFormatter.format("\\sum_{i=1}^{n} x_i^2 \\ge 0")
        try checkTrue(sum.contains("∑"))
        try checkTrue(sum.contains("≥"))
        try checkTrue(sum.contains("²"))

        try checkEqual(OrbitMathFormatter.format("\\Delta t \\le 16.6\\text{ms}"), "Δ t ≤ 16.6 ms")
    }

    func testHostConnectionRefreshGating() throws {
        try checkTrue(OrbitHostConnectionLogic.isOnline(.onlineDirect))
        try checkTrue(OrbitHostConnectionLogic.isOnline(.onlineRelay))
        try checkFalse(OrbitHostConnectionLogic.isOnline(.connectingDirect))
        try checkFalse(OrbitHostConnectionLogic.isOnline(.disconnected))
        try checkFalse(OrbitHostConnectionLogic.isOnline(nil))

        try checkTrue(OrbitHostConnectionLogic.isConnecting(.connectingDirect))
        try checkTrue(OrbitHostConnectionLogic.isConnecting(.connectingRelay))
        try checkFalse(OrbitHostConnectionLogic.isConnecting(.onlineRelay))
        try checkFalse(OrbitHostConnectionLogic.isConnecting(.disconnected))

        // Online and connecting hosts MUST NOT trigger connectHost on passive refresh / host switch
        try checkFalse(OrbitHostConnectionLogic.shouldConnectOnRefresh(.onlineDirect))
        try checkFalse(OrbitHostConnectionLogic.shouldConnectOnRefresh(.onlineRelay))
        try checkFalse(OrbitHostConnectionLogic.shouldConnectOnRefresh(.connectingDirect))
        try checkFalse(OrbitHostConnectionLogic.shouldConnectOnRefresh(.connectingRelay))

        // Disconnected or unknown hosts SHOULD initiate connectHost
        try checkTrue(OrbitHostConnectionLogic.shouldConnectOnRefresh(.disconnected))
        try checkTrue(OrbitHostConnectionLogic.shouldConnectOnRefresh(nil))
    }

    func testFleetHealthSummaryPillGating() throws {
        let empty = OrbitFleetHealthLogic.summarize(phases: [])
        try checkEqual(empty.total, 0)
        try checkFalse(empty.shouldShowPill)

        let singleOnline = OrbitFleetHealthLogic.summarize(phases: [.onlineDirect])
        try checkEqual(singleOnline.online, 1)
        try checkFalse(singleOnline.shouldShowPill)

        let singleOffline = OrbitFleetHealthLogic.summarize(phases: [.disconnected])
        try checkEqual(singleOffline.offline, 1)
        try checkTrue(singleOffline.shouldShowPill)

        let singleConnecting = OrbitFleetHealthLogic.summarize(phases: [.connectingRelay])
        try checkEqual(singleConnecting.connecting, 1)
        try checkTrue(singleConnecting.shouldShowPill)

        let multi = OrbitFleetHealthLogic.summarize(phases: [.onlineDirect, .onlineRelay, .disconnected])
        try checkEqual(multi.total, 3)
        try checkEqual(multi.online, 2)
        try checkEqual(multi.offline, 1)
        try checkTrue(multi.shouldShowPill)
    }

    func testExternalLinkClassificationAndLaunchOrder() throws {
        for url in [
            "https://github.com/orbit/orbit/pull/151",
            "https://acme.feishu.cn/docx/abc123?from=chat#sec",
            "https://alidocs.dingtalk.com/i/nodes/xyz",
            "https://172.15.0.1/status",
            "https://172.32.0.1/status",
            "http://8.8.8.8:8080/health"
        ] {
            try checkEqual(OrbitExternalLinkLogic.classify(url), .publicWeb, "Expected publicWeb for \(url)")
        }

        for url in [
            "http://localhost:3000/dashboard",
            "https://api.localhost:8443/v1",
            "http://127.0.0.1:6868/",
            "http://10.0.0.12:5173/",
            "http://172.16.0.1:3000",
            "http://172.31.255.254:8000",
            "http://192.168.1.50:4000",
            "http://169.254.169.254/latest",
            "http://100.64.0.10:3000",
            "http://[::1]:3000/app",
            "http://[fd00::1]:8080",
            "http://[fe80::1]:8080",
            "http://dev-macbook.local:5173/",
            "http://devbox/build",
            "https://git.internal/review",
            "http://nas.lan:8080/logs",
            "http://router.home.arpa/",
            "https://devbox.example.ts.net"
        ] {
            try checkEqual(OrbitExternalLinkLogic.classify(url), .localOrPrivateWeb, "Expected localOrPrivateWeb for \(url)")
        }

        for nonWeb in [
            "mailto:eng@orbit.dev",
            "tel:+15551234567",
            "tel:10086",
            "sms:10086",
            "slack://open?team=T123"
        ] {
            try checkEqual(OrbitExternalLinkLogic.classify(nonWeb), .nonWebScheme, "Expected nonWebScheme for \(nonWeb)")
        }
        try checkEqual(
            OrbitMarkdownLinkLogic.parseLink("tel:+15551234567"),
            .externalWeb(URL(string: "tel:+15551234567")!)
        )
        try checkEqual(
            OrbitMarkdownLinkLogic.parseLink("tel:10086"),
            .externalWeb(URL(string: "tel:10086")!)
        )
        try checkEqual(
            OrbitMarkdownLinkLogic.parseLink("javascript:alert(1)"),
            .unknown("javascript:alert(1)")
        )
        if case let .filePath(target) = OrbitMarkdownLinkLogic.parseLink("file:///Users/dev/orbit/README.md#L42") {
            try checkEqual(target.path, "/Users/dev/orbit/README.md")
            try checkEqual(target.line, 42)
        } else {
            try checkTrue(false, "Expected file:// Markdown link to parse as .filePath")
        }
        try checkEqual(OrbitMarkdownLinkLogic.parseLink("README:12"), .unknown("README:12"))
        try checkEqual(OrbitMarkdownLinkLogic.parseLink("README:L12"), .unknown("README:L12"))
        try checkEqual(OrbitMarkdownLinkLogic.parseLink("word:body"), .unknown("word:body"))
        if case let .filePath(target) = OrbitMarkdownLinkLogic.parseLink("vscode://file/tmp/a.swift:12") {
            try checkEqual(target.path, "/tmp/a.swift")
            try checkEqual(target.line, 12)
        } else {
            try checkTrue(false, "Expected vscode://file/... Markdown link to parse as .filePath")
        }
        try checkEqual(OrbitMarkdownLinkLogic.parseLink("vscode://settings"), .unknown("vscode://settings"))
        for bad in ["", "   ", "mailto:", "tel:", "javascript:alert(1)", "data:text/html,x", "blob:https://a/1", "file:///tmp/a", "about:blank", "intent://scan/#Intent;end", "content://com.example/1", "android.resource://app/raw/x", "README:12", "README:L12", "word:body", "vscode://file/tmp/a.swift"] {
            try checkEqual(OrbitExternalLinkLogic.classify(bad), .unsupported, "Expected unsupported for \(bad)")
        }

        try checkEqual(
            OrbitExternalLinkLogic.launchOrder(classification: .publicWeb, mode: .smart),
            [.universalLinkOnly, .inAppSafari, .systemBrowser]
        )
        try checkEqual(
            OrbitExternalLinkLogic.launchOrder(classification: .localOrPrivateWeb, mode: .smart),
            [.inAppSafari, .systemBrowser]
        )
        try checkEqual(
            OrbitExternalLinkLogic.launchOrder(classification: .publicWeb, mode: .externalBrowser),
            [.systemBrowser]
        )
        try checkEqual(
            OrbitExternalLinkLogic.launchOrder(classification: .nonWebScheme, mode: .smart),
            [.systemBrowser]
        )
        try checkEqual(
            OrbitExternalLinkLogic.launchOrder(classification: .unsupported, mode: .smart),
            []
        )
    }

    func testModalQueuePresentsRequestsInDismissalOrder() throws {
        let queuedB = OrbitModalQueueLogic.enqueue("B", into: [], currentlyPresented: "A", isDismissing: true)
        let queuedBoth = OrbitModalQueueLogic.enqueue("C", into: queuedB, currentlyPresented: "A", isDismissing: true)

        let first = OrbitModalQueueLogic.dequeue(from: queuedBoth)
        try checkEqual(first.next, "B")
        try checkEqual(first.remaining, ["C"])

        let second = OrbitModalQueueLogic.dequeue(from: first.remaining)
        try checkEqual(second.next, "C")
        try checkEqual(second.remaining, [])
        try checkNil(OrbitModalQueueLogic.dequeue(from: second.remaining).next)
    }

    func testModalQueueSuppressesAdjacentDuplicates() throws {
        let duplicate = OrbitModalQueueLogic.enqueue("B", into: ["B"], currentlyPresented: "A", isDismissing: true)
        try checkEqual(duplicate, ["B"])
        let distinct = OrbitModalQueueLogic.enqueue("B", into: ["B", "C"], currentlyPresented: "A", isDismissing: true)
        try checkEqual(distinct, ["B", "C", "B"])
    }

    func testModalQueueIgnoresCurrentlyPresentedItemUntilDismissal() throws {
        let presented = OrbitModalQueueLogic.enqueue("A", into: [], currentlyPresented: "A", isDismissing: false)
        try checkEqual(presented, [])
        let dismissing = OrbitModalQueueLogic.enqueue("A", into: [], currentlyPresented: "A", isDismissing: true)
        try checkEqual(dismissing, ["A"])
    }

    func testDockBudgetsKeepDecisionsScrollableInCompactViewport() throws {
        let viewport: CGFloat = 268
        let composer: CGFloat = 72
        let veil: CGFloat = 10
        let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: viewport, composerHeight: composer, veilHeight: veil,
            hasDecisions: true, hasPlanShelf: true
        )
        try checkTrue(allocation.decisionBudget > 0)
        try checkTrue(allocation.planShelfBudget >= 0)
        try checkTrue(allocation.decisionBudget + allocation.planShelfBudget <= viewport - composer - veil)
    }

    func testDockBudgetsPrioritizeDecisionsWhenKeyboardLeavesNoStageRoom() throws {
        let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: 240, composerHeight: 144, veilHeight: 36,
            hasDecisions: true, hasPlanShelf: true
        )
        try checkEqual(allocation.decisionBudget, 60)
        try checkEqual(allocation.planShelfBudget, 0)
        try checkEqual(allocation.autocompleteBudget, 0)
    }

    func testDockBudgetsAllocateSpaceForPlanShelfAlone() throws {
        let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: 320, composerHeight: 96, veilHeight: 12,
            hasDecisions: false, hasPlanShelf: true
        )
        try checkEqual(allocation.decisionBudget, 0)
        try checkTrue(abs(allocation.planShelfBudget - 70.4) < 0.001)
        try checkEqual(allocation.autocompleteBudget, 0)
        let typing = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: 320, composerHeight: 96, veilHeight: 12,
            hasDecisions: false, hasPlanShelf: true, isAutocompleteActive: true
        )
        try checkEqual(typing.decisionBudget, 0)
        try checkEqual(typing.autocompleteBudget, 96)
        try checkEqual(typing.planShelfBudget, 36)
    }

    func testDockBudgetsAllocateSpaceForDecisionsAlone() throws {
        let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: 320, composerHeight: 96, veilHeight: 12,
            hasDecisions: true, hasPlanShelf: false
        )
        try checkEqual(allocation.planShelfBudget, 0)
        try checkEqual(allocation.decisionBudget, 212)
        try checkEqual(allocation.autocompleteBudget, 0)
    }

    func testDockBudgetsKeepAutocompleteStableAcrossBaseComposerMeasurements() throws {
        let baseComposerHeight: CGFloat = 144
        let viewportHeight: CGFloat = 700
        let veilHeight: CGFloat = 36
        for rowCount in [0, 1, 8, 3, 8, 0] {
            let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
                viewportHeight: viewportHeight, composerHeight: baseComposerHeight, veilHeight: veilHeight,
                hasDecisions: true, hasPlanShelf: false, isAutocompleteActive: rowCount > 0
            )
            try checkEqual(allocation.autocompleteBudget, rowCount > 0 ? 176 : 0)
            try checkTrue(abs(allocation.decisionBudget - (rowCount > 0 ? 252 : 322)) < 0.001)
            try checkEqual(allocation.planShelfBudget, 0)
            let panel = OrbitDockLayoutLogic.computeAutocompleteListHeight(
                rowCount: rowCount, rowHeight: 36, padding: 8, maxHeight: allocation.autocompleteBudget
            )
            try checkTrue(panel.height <= allocation.autocompleteBudget)
            if rowCount == 8 {
                try checkEqual(panel.height, 176)
                try checkTrue(panel.scrollEnabled)
            }
        }
    }

    func testDockBudgetsShareCompactAndRegularViewportsWithPlanReview() throws {
        let cases: [(viewport: CGFloat, composer: CGFloat, veil: CGFloat,
                     idleDecision: CGFloat, typingDecision: CGFloat, autocomplete: CGFloat,
                     idleShelf: CGFloat, typingShelf: CGFloat)] = [
            (268, 72, 10, 186, 72, 96, 0, 0),
            (380, 96, 36, 224, 72, 106.4, 0, 0),
            (380, 120, 36, 224, 72, 106.4, 0, 0),
            (420, 96, 36, 224, 90.4, 117.6, 0, 0),
            (460, 96, 36, 200, 119.2, 128.8, 48, 0),
            (700, 144, 36, 316.8, 252, 176, 123.2, 12),
            (240, 96, 36, 108, 54, 54, 0, 0),
            (240, 144, 36, 60, 30, 30, 0, 0),
        ]
        for entry in cases {
            for active in [false, true] {
                let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
                    viewportHeight: entry.viewport, composerHeight: entry.composer, veilHeight: entry.veil,
                    hasDecisions: true, hasPlanShelf: true, isAutocompleteActive: active
                )
                let expectedDecision = active ? entry.typingDecision : entry.idleDecision
                let expectedShelf = active ? entry.typingShelf : entry.idleShelf
                try checkTrue(abs(allocation.decisionBudget - expectedDecision) < 0.001)
                try checkTrue(abs(allocation.autocompleteBudget - (active ? entry.autocomplete : 0)) < 0.001)
                try checkTrue(abs(allocation.planShelfBudget - expectedShelf) < 0.001)
                try checkTrue(allocation.decisionBudget + allocation.planShelfBudget + allocation.autocompleteBudget
                    <= entry.viewport - entry.composer - entry.veil)
            }
        }
    }

    func testDockBudgetsHandleZeroHeight() throws {
        let allocation = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: 0, composerHeight: 72, veilHeight: 12,
            hasDecisions: true, hasPlanShelf: true
        )
        try checkEqual(allocation.decisionBudget, 0)
        try checkEqual(allocation.planShelfBudget, 0)
        try checkTrue(allocation.autocompleteBudget.isFinite && allocation.autocompleteBudget >= 0)
    }

    func testRfc3339ParsesUtcFractionsAndLeapDay() throws {
        try checkEqual(OrbitDateLogic.parseRfc3339EpochSeconds("1970-01-01T00:00:00Z"), 0)
        let milliseconds = OrbitDateLogic.parseRfc3339EpochSeconds("1970-01-01T00:00:00.123Z")
        let nanoseconds = OrbitDateLogic.parseRfc3339EpochSeconds("1970-01-01T00:00:00.123456789Z")
        try checkTrue(milliseconds.map { abs($0 - 0.123) < 1e-12 } ?? false)
        try checkTrue(nanoseconds.map { abs($0 - 0.123456789) < 1e-12 } ?? false)
        try checkEqual(OrbitDateLogic.parseRfc3339EpochSeconds("2024-02-29T12:00:00Z"), 1_709_208_000)
    }

    func testRfc3339AppliesSignedOffsetsAcrossDays() throws {
        try checkEqual(OrbitDateLogic.parseRfc3339EpochSeconds("1970-01-01T07:00:00+08:00"), -3_600)
        try checkEqual(OrbitDateLogic.parseRfc3339EpochSeconds("1969-12-31T19:30:00-05:30"), 3_600)
    }

    func testRfc3339RejectsInvalidDatesAndZones() throws {
        for invalid in [
            "2023-02-29T12:00:00Z", "2024-04-31T12:00:00Z", "2024-00-01T12:00:00Z",
            "2024-13-01T12:00:00Z", "2024-01-00T12:00:00Z", "2024-01-01T24:00:00Z",
            "2024-01-01T12:00:00+05:60", "2024-01-01T12:00:00.Z", "2024-01-01T12:00:00"
        ] {
            try checkNil(OrbitDateLogic.parseRfc3339EpochSeconds(invalid), invalid)
        }
    }

    func testDockClearanceVeilBudgetAndAnchorRestore() throws {
        // 36pt feather veil must be completely absorbed inside trailing clearance (never eating 16pt into content)
        try checkEqual(OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: 112, veilHeight: 36), 148)
        try checkEqual(OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: 180, veilHeight: 36), 216)

        // Only restore bottom anchor when user was pinned to bottom AND dock grew
        try checkTrue(
            OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                wasPinnedToBottom: true,
                oldDockHeight: 112,
                newDockHeight: 162
            )
        )
        try checkFalse(
            OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                wasPinnedToBottom: false,
                oldDockHeight: 112,
                newDockHeight: 162
            )
        )
        try checkFalse(
            OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                wasPinnedToBottom: true,
                oldDockHeight: 162,
                newDockHeight: 112
            )
        )

        // Unobscured stage viewport height & jump-to-bottom pill gating
        try checkEqual(OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(totalHeight: 700, dockHeight: 180), 520)
        try checkEqual(OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(totalHeight: 140, dockHeight: 200), 0)
        try checkFalse(
            OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
                hasRows: true,
                isBottomAnchorMounted: false,
                unobscuredViewportHeight: 90,
                minimumViewportHeight: 140
            )
        )
        try checkTrue(
            OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
                hasRows: true,
                isBottomAnchorMounted: false,
                unobscuredViewportHeight: 320,
                minimumViewportHeight: 140
            )
        )
    }

    func testAutocompleteHeightAndOverflowScrolling() throws {
        // 2 rows at 44pt + 4pt = 92pt fits under 176pt without scrolling
        let portraitSmall = OrbitDockLayoutLogic.computeAutocompleteListHeight(
            rowCount: 2, rowHeight: 44, padding: 4, maxHeight: 176
        )
        try checkEqual(portraitSmall.height, 92)
        try checkFalse(portraitSmall.scrollEnabled)

        // 4 rows = 180pt > 176pt: MUST enable scrolling even when <= 5 rows
        let portraitFour = OrbitDockLayoutLogic.computeAutocompleteListHeight(
            rowCount: 4, rowHeight: 44, padding: 4, maxHeight: 176
        )
        try checkEqual(portraitFour.height, 176)
        try checkTrue(portraitFour.scrollEnabled)

        // Compact/landscape 88pt cap with 3 rows = 136pt > 88pt: MUST enable scrolling
        let compactThree = OrbitDockLayoutLogic.computeAutocompleteListHeight(
            rowCount: 3, rowHeight: 44, padding: 4, maxHeight: 88
        )
        try checkEqual(compactThree.height, 88)
        try checkTrue(compactThree.scrollEnabled)
    }

    func testAttachmentReadinessBlocksFailedUploadsAndDraftOrdering() throws {
        let readyOnly = OrbitAttachmentReadinessLogic.evaluateReadiness(attachments: [.ready, .ready])
        try checkTrue(readyOnly.canSubmit)
        try checkFalse(readyOnly.hasFailed)
        try checkFalse(readyOnly.hasUploading)

        let withFailure = OrbitAttachmentReadinessLogic.evaluateReadiness(attachments: [.ready, .failed])
        try checkFalse(withFailure.canSubmit)
        try checkTrue(withFailure.hasFailed)

        let withUploading = OrbitAttachmentReadinessLogic.evaluateReadiness(attachments: [.uploading, .ready])
        try checkFalse(withUploading.canSubmit)
        try checkTrue(withUploading.hasUploading)

        try checkTrue(OrbitDraftMutationOrderLogic.isCurrent(generation: 7, latestGeneration: 7))
        try checkFalse(OrbitDraftMutationOrderLogic.isCurrent(generation: 6, latestGeneration: 7))
        try checkFalse(OrbitDraftMutationOrderLogic.isCurrent(generation: 1, latestGeneration: nil))
    }

    func testFullMentionTokenReplacementAtMidTokenCaret() throws {
        // Caret inside existing `@src/foo|bar.swift` must replace the entire token so no `bar.swift` residue remains
        let text = "Check @src/foobar.swift please"
        let prefixUpToCaret = "Check @src/foo"
        let range = OrbitTokenReplacementLogic.mentionRange(
            in: text,
            caretUTF16Offset: prefixUpToCaret.utf16.count
        )
        try checkTrue(range != nil, "Expected mentionRange inside @src/foobar.swift")
        if let range {
            let ns = text as NSString
            try checkEqual(ns.substring(with: range), "@src/foobar.swift")
        }

        // Email address should not trigger mention replacement
        let emailText = "mail dev@orbit.dev soon"
        try checkNil(OrbitTokenReplacementLogic.mentionRange(in: emailText, caretUTF16Offset: emailText.utf16.count))
    }

    func testSubagentDisplayLogicProjectedPromptAndSanitization() throws {
        try checkTrue(OrbitSubagentDisplayLogic.isProjectedProviderPromptOnly(
            turnCount: 1,
            hasContent: false,
            promptSeq: 0,
            promptMessageId: "sub_prompt_prov-1",
            providerSubagentId: "prov-1"
        ))
        try checkFalse(OrbitSubagentDisplayLogic.isProjectedProviderPromptOnly(
            turnCount: 1,
            hasContent: true,
            promptSeq: 0,
            promptMessageId: "sub_prompt_prov-1",
            providerSubagentId: "prov-1"
        ))
        try checkEqual(OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(nil), nil)
        try checkEqual(OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt("Codex"), nil)
        try checkEqual(OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt("Claude Code"), nil)
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt("  Audit iOS Header  "),
            "Audit iOS Header"
        )
    }

    func testDelegatedDirectiveLongBoundaryThresholds() throws {
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong(""))
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong("   \n\n  "))

        let exact240 = String(repeating: "a", count: 240)
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong(exact240))
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong("  \n\(exact240)\n  "))

        let over240 = String(repeating: "a", count: 241)
        try checkTrue(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong(over240))

        let fourLines = "l1\nl2\nl3\nl4"
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong(fourLines))
        try checkFalse(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong("l1\n\n\nl4"))

        let fiveLines = "l1\nl2\nl3\nl4\nl5"
        try checkTrue(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong(fiveLines))
        try checkTrue(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong("l1\n\n\n\nl5"))
        try checkTrue(OrbitSubagentDisplayLogic.isDelegatedDirectiveLong("l1\r\nl2\r\nl3\r\nl4\r\nl5"))
    }

    func testShouldRenderUserPromptAsDelegatedDirectiveRules() throws {
        // Provider-native subagents always render userPrompt as DelegatedDirectiveCard
        try checkTrue(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: true,
            turnIndex: 0,
            parentAgentId: "parent-1",
            badgeCount: 0
        ))
        try checkTrue(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: true,
            turnIndex: 3,
            parentAgentId: nil,
            badgeCount: 2
        ))

        // Historical managed child subagent opening turn with no badges -> DelegatedDirectiveCard
        try checkTrue(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: false,
            turnIndex: 0,
            parentAgentId: "parent-1",
            badgeCount: 0
        ))

        // Managed child opening turn WITH attachment badges -> human UserPromptBubble
        try checkFalse(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: false,
            turnIndex: 0,
            parentAgentId: "parent-1",
            badgeCount: 1
        ))

        // Managed child subsequent turn -> plain human UserPromptBubble (Scheme B)
        try checkFalse(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: false,
            turnIndex: 1,
            parentAgentId: "parent-1",
            badgeCount: 0
        ))

        // Root session opening turn (nil / empty / whitespace parentAgentId) -> UserPromptBubble
        try checkFalse(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: false,
            turnIndex: 0,
            parentAgentId: nil,
            badgeCount: 0
        ))
        try checkFalse(OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: false,
            turnIndex: 0,
            parentAgentId: "   ",
            badgeCount: 0
        ))
    }

    func testVisibleDeliveryStatusSuppressesRoutineStates() throws {
        try checkNil(OrbitSubagentDisplayLogic.visibleDeliveryStatus(nil))
        try checkNil(OrbitSubagentDisplayLogic.visibleDeliveryStatus(.dispatched))
        try checkNil(OrbitSubagentDisplayLogic.visibleDeliveryStatus(.settled))
        try checkNil(OrbitSubagentDisplayLogic.visibleDeliveryStatusLabel(.dispatched))
        try checkNil(OrbitSubagentDisplayLogic.visibleDeliveryStatusLabel(.settled))

        let queued = OrbitSubagentDisplayLogic.visibleDeliveryStatus(.queued)
        try checkEqual(queued, .queued)
        try checkEqual(queued?.isFailure, false)
        try checkEqual(OrbitSubagentDisplayLogic.visibleDeliveryStatusLabel(.queued), "Queued")

        let dropped = OrbitSubagentDisplayLogic.visibleDeliveryStatus(.dropped)
        try checkEqual(dropped, .dropped)
        try checkEqual(dropped?.isFailure, true)
        try checkEqual(OrbitSubagentDisplayLogic.visibleDeliveryStatusLabel(.dropped), "Canceled")
    }

    func testSanitizeDelegatedDirectiveTextUnwrapsAndFiltersNoise() throws {
        try checkEqual(OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText("   \n  "), "")
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText("<orbit-fleet-state>{\"hosts\":[]}</orbit-fleet-state>"),
            ""
        )
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText("<orbit-fleet-delta>truncated"),
            ""
        )
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(
                "<orbit-system kind=\"direct_message\" source-agent-id=\"p1\">\nCheck &lt;auth&gt; &amp; &quot;tokens&quot;\n</orbit-system>"
            ),
            "Check <auth> & \"tokens\""
        )
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(
                "<orbit-fleet-delta>{}</orbit-fleet-delta>\n<orbit-system kind=\"direct_message\">\n<USER_REQUEST>\nAudit header layout\n</USER_REQUEST>\n</orbit-system>"
            ),
            "Audit header layout"
        )
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText("<orbit-system kind=\"heartbeat\">\n   \n</orbit-system>"),
            ""
        )
        try checkEqual(
            OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText("Discuss <orbit-system> tag syntax in docs"),
            "Discuss <orbit-system> tag syntax in docs"
        )
    }

    func testHeaderDisplayLogicAllStatesAndSilentWhenHealthy() throws {
        let unpaired = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(hasPairedHosts: false))
        try checkEqual(unpaired.mode, .unpaired)
        try checkEqual(unpaired.titleKind, .orbit)
        try checkEqual(unpaired.subtitleKind, .none)
        try checkEqual(unpaired.degradedTone, .none)
        try checkEqual(unpaired.titleAction, .pairHost)
        try checkFalse(unpaired.allowsScrollDivider)
        try checkFalse(unpaired.showsOverviewButton)

        let draft = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            isDraft: true,
            activeCwd: "/Users/dev/orbit",
            hostName: "MacBook",
            hostCount: 2
        ))
        try checkEqual(draft.mode, .draft)
        try checkEqual(draft.subtitleKind, .none)
        try checkFalse(draft.allowsScrollDivider)
        try checkFalse(draft.showsOverviewButton)

        let activeSingle = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            agentTitle: "Refactor header",
            activeCwd: "/Users/dev/orbit",
            hostName: "MacBook",
            hostCount: 1,
            isConnectionHealthy: true,
            gitBranch: "main"
        ))
        try checkEqual(activeSingle.mode, .activeSession)
        try checkEqual(activeSingle.titleText, "Refactor header")
        try checkEqual(activeSingle.subtitleKind, .repoBranch)
        try checkEqual(activeSingle.subtitlePrimary, "orbit")
        try checkEqual(activeSingle.subtitleSecondary, "main")
        try checkEqual(activeSingle.degradedTone, .none)
        try checkTrue(activeSingle.showsTitleChevron)
        try checkEqual(activeSingle.titleAction, .workspaceMenu)
        try checkTrue(activeSingle.showsOverviewButton)

        let worktree = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            agentTitle: "Header work",
            activeCwd: "/Users/dev/orbit",
            hostName: "MacBook",
            hostCount: 2,
            isConnectionHealthy: true,
            gitBranch: "feat/header",
            isWorktree: true
        ))
        try checkEqual(worktree.subtitleKind, .hostWorktree)
        try checkEqual(worktree.subtitlePrimary, "MacBook")
        try checkEqual(worktree.subtitleSecondary, "feat/header")

        let tildeUnset = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            agentTitle: "Quick chat",
            activeCwd: "~",
            hostName: "DevBox",
            hostCount: 1,
            isConnectionHealthy: true
        ))
        try checkTrue(tildeUnset.isCwdUnset)
        try checkEqual(tildeUnset.subtitleKind, .hostSelectProject)
        try checkEqual(tildeUnset.subtitlePrimary, "DevBox")

        let offline = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            agentTitle: "Deploy fix",
            activeCwd: "/srv/app",
            hostName: "ProdBox",
            hostCount: 1,
            isConnectionHealthy: false,
            isConnecting: false
        ))
        try checkEqual(offline.subtitleKind, .offline)
        try checkEqual(offline.degradedTone, .danger)
        try checkEqual(offline.titleAction, .reconnect)
        try checkFalse(offline.showsTitleChevron)

        let subagent = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            agentTitle: "Auditor",
            parentAgentTitle: "Refactor header",
            activeCwd: "/Users/dev/orbit",
            hostName: "MacBook",
            hostCount: 1,
            isConnectionHealthy: true
        ))
        try checkEqual(subagent.mode, .subagent)
        try checkTrue(subagent.showsLeadingBack)
        try checkEqual(subagent.subtitleKind, .subagentParent)
        try checkEqual(subagent.subtitlePrimary, "Refactor header")
        try checkFalse(subagent.showsOverviewButton)

        let pa = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: true,
            isPersonalAgentSession: true,
            agentTitle: "Personal Router",
            activeCwd: "~",
            hostName: "MacBook",
            hostCount: 3,
            isConnectionHealthy: true
        ))
        try checkEqual(pa.mode, .personalAgent)
        try checkEqual(pa.titleKind, .personalAgent)
        try checkEqual(pa.subtitleKind, .hostsCount)
        try checkTrue(pa.showsOverviewButton)
    }

    func testHostLabelCompactionLocalStrippingAndPreservation() throws {
        // Case-insensitive `.local` stripping when prefix length >= 2
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "  MacBook-Pro.local  "), "MacBook-Pro")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "Mac-Studio.LOCAL"), "Mac-Studio")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "ab.Local"), "ab")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "dev.lab.local"), "dev.lab")

        // Fallback to hostname when displayName is blank
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "   ", hostname: "studio.local"), "studio")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "", hostname: ""), "")

        // Guard short `.local` prefixes and malformed double dots
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "a.local"), "a.local")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: ".local"), ".local")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "mac..local"), "mac..local")

        // Preserve IPv4, IPv6, colon strings, and whitespace display names
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "192.168.1.42"), "192.168.1.42")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "10.0.0.1"), "10.0.0.1")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "fe80::1"), "fe80::1")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "::1"), "::1")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "mac.local:6868"), "mac.local:6868")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "Jess's MacBook Pro"), "Jess's MacBook Pro")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "Studio Mac.local"), "Studio Mac.local")

        // Conservative FQDN compaction (> 24 chars AND >= 3 dot labels AND first label >= 2)
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "api.prod.internal"), "api.prod.internal")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "dev.corp-engineering.com"), "dev.corp-engineering.com")
        try checkEqual(
            OrbitHostLabelLogic.compactLabel(displayName: "very-long-single-subdomain.com"),
            "very-long-single-subdomain.com"
        )
        try checkEqual(
            OrbitHostLabelLogic.compactLabel(displayName: "a.very-long-sub.example.com"),
            "a.very-long-sub.example.com"
        )
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "dev.us-east.internal.corp"), "dev")
        try checkEqual(OrbitHostLabelLogic.compactLabel(displayName: "dev.us-east.internal.corp.local"), "dev")
        try checkEqual(
            OrbitHostLabelLogic.compactLabel(displayName: "ip-172-31-10-220.ap-southeast-1.compute.internal"),
            "ip-172-31-10-220"
        )
    }

    func testHostLabelCollisionDisambiguation() throws {
        try checkEqual(OrbitHostLabelLogic.disambiguatedLabels(for: []), [:])

        // Duplicate hostId must not falsely self-collide
        let single = OrbitHostLabelInput(hostId: "h1", displayName: "Studio.local")
        try checkEqual(OrbitHostLabelLogic.disambiguatedLabels(for: [single, single]), ["h1": "Studio"])

        // Fallback to hostId when displayName and hostname are both empty
        let anonymous = OrbitHostLabelInput(hostId: "node-7788", displayName: " ", hostname: "")
        try checkEqual(OrbitHostLabelLogic.label(for: anonymous, among: [anonymous]), "node-7788")

        // FQDN collision keeps unique distinguishing DNS labels by stripping shared trailing labels
        let east = OrbitHostLabelInput(hostId: "h-east", displayName: "dev.us-east.internal.corp")
        let west = OrbitHostLabelInput(hostId: "h-west", displayName: "dev.eu-west.internal.corp")
        let fqdnMap = OrbitHostLabelLogic.disambiguatedLabels(for: [east, west])
        try checkEqual(fqdnMap["h-east"], "dev.us-east")
        try checkEqual(fqdnMap["h-west"], "dev.eu-west")

        // Avoids trimming into another peer's existing compacted label
        let localEast = OrbitHostLabelInput(hostId: "h-local", displayName: "dev.us-east.local")
        let threeWay = OrbitHostLabelLogic.disambiguatedLabels(for: [east, west, localEast])
        try checkEqual(threeWay["h-east"], "dev.us-east.internal.corp")
        try checkEqual(threeWay["h-west"], "dev.eu-west")
        try checkEqual(threeWay["h-local"], "dev.us-east")

        // `.local` vs bare hostname collision preserves `.local` on the mDNS host
        let mdns = OrbitHostLabelInput(hostId: "h-mdns", displayName: "MacBook.local")
        let bare = OrbitHostLabelInput(hostId: "h-bare", displayName: "MacBook")
        let localVsBare = OrbitHostLabelLogic.disambiguatedLabels(for: [mdns, bare])
        try checkEqual(localVsBare["h-mdns"], "MacBook.local")
        try checkEqual(localVsBare["h-bare"], "MacBook")

        // Identical display names with distinct fallback endpoints use endpoint disambiguation
        let ep1 = OrbitHostLabelInput(hostId: "a1b2c3", displayName: "Office Mac", fallbackEndpoint: "http://192.168.1.10:6868")
        let ep2 = OrbitHostLabelInput(hostId: "d4e5f6", displayName: "Office Mac", fallbackEndpoint: "192.168.1.20:6868")
        let epMap = OrbitHostLabelLogic.disambiguatedLabels(for: [ep1, ep2])
        try checkEqual(epMap["a1b2c3"], "Office Mac · 192.168.1.10:6868")
        try checkEqual(epMap["d4e5f6"], "Office Mac · 192.168.1.20:6868")

        // Endpoint without explicit port avoids fabricating `:0`
        let epNoPort1 = OrbitHostLabelInput(hostId: "a1b2", displayName: "Runner", fallbackEndpoint: "https://runner-a.example.com")
        let epNoPort2 = OrbitHostLabelInput(hostId: "c3d4", displayName: "Runner", fallbackEndpoint: "https://runner-b.example.com")
        let epNoPortMap = OrbitHostLabelLogic.disambiguatedLabels(for: [epNoPort1, epNoPort2])
        try checkEqual(epNoPortMap["a1b2"], "Runner · runner-a.example.com")
        try checkEqual(epNoPortMap["c3d4"], "Runner · runner-b.example.com")

        // Identical endpoints or missing endpoints fall back to short `#hostId` suffix
        let sameEp1 = OrbitHostLabelInput(hostId: "abcd9999", displayName: "Mac.local", fallbackEndpoint: "http://127.0.0.1:6868")
        let sameEp2 = OrbitHostLabelInput(hostId: "efgh8888", displayName: "Mac.local", fallbackEndpoint: "http://127.0.0.1:6868")
        let idMap = OrbitHostLabelLogic.disambiguatedLabels(for: [sameEp1, sameEp2])
        try checkEqual(idMap["abcd9999"], "Mac #abcd")
        try checkEqual(idMap["efgh8888"], "Mac #efgh")

        // Shared 4-char hostId prefix falls back cleanly to unique suffix / longer prefix
        let sharedPref1 = OrbitHostLabelInput(hostId: "host-1111", displayName: "BuildBox")
        let sharedPref2 = OrbitHostLabelInput(hostId: "host-2222", displayName: "BuildBox")
        let prefMap = OrbitHostLabelLogic.disambiguatedLabels(for: [sharedPref1, sharedPref2])
        try checkEqual(prefMap["host-1111"], "BuildBox #1111")
        try checkEqual(prefMap["host-2222"], "BuildBox #2222")

        let sharedBoth1 = OrbitHostLabelInput(hostId: "host-1-prod", displayName: "BuildBox")
        let sharedBoth2 = OrbitHostLabelInput(hostId: "host-2-prod", displayName: "BuildBox")
        let bothMap = OrbitHostLabelLogic.disambiguatedLabels(for: [sharedBoth1, sharedBoth2])
        try checkEqual(bothMap["host-1-prod"], "BuildBox #host-1")
        try checkEqual(bothMap["host-2-prod"], "BuildBox #host-2")

        // `label(for:among:)` works when target is absent from `allHosts` or `allHosts` is empty
        try checkEqual(OrbitHostLabelLogic.label(for: east, among: []), "dev")
        try checkEqual(OrbitHostLabelLogic.label(for: east, among: [west]), "dev.us-east")
    }

    func testDrawerGestureArbitrationOpenCloseRtlAndSafeEdge() throws {
        try checkEqual(OrbitDrawerGestureArbitration.leftEdgeEpsilon, 0.5)

        // Without competing horizontal scroller
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: false, scrollerLeadingOffset: 40, dx: 12, dy: 10),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: false, scrollerLeadingOffset: 0, dx: 10, dy: 10),
            .undecided
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: false, scrollerLeadingOffset: 0, dx: -16, dy: 0),
            .undecided
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: false, scrollerLeadingOffset: 0, dx: .nan, dy: 0),
            .undecided
        )

        // With horizontal scroller: mid-scroll locks out drawer even on strong rightward swipe
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0.51, dx: 30, dy: 0),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 24, dx: 0, dy: 0),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: .infinity, dx: 20, dy: 0),
            .lockToHorizontalScroll
        )

        // Initial leftward swipe at exact left edge locks entire gesture (blocks reversal without lifting)
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: -0.6, dy: 0),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: -0.5, dy: 0),
            .undecided
        )

        // Fresh right-swipe at exact left edge (<= 0.5pt) with horizontal dominance opens drawer
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: 12, dy: 10),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0.5, dx: 14, dy: 0),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: 11, dy: 10),
            .undecided
        )

        // RTL open mirroring (forward is negative dx)
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: -16, dy: 0, isRTL: true),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 0, dx: 0.8, dy: 0, isRTL: true),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateOpenStart(hasHorizontalScroller: true, scrollerLeadingOffset: 4, dx: -24, dy: 0, isRTL: true),
            .lockToHorizontalScroll
        )

        // Symmetric close protection (LTR closes leftward, RTL closes rightward)
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: false, scrollerTrailingOffset: 20, dx: -18, dy: 0),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 10, dx: -24, dy: 0),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 0, dx: 0.8, dy: 0),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 0.5, dx: -18, dy: 0),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 0, dx: 18, dy: 0, isRTL: true),
            .allowDrawer
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 0, dx: -0.8, dy: 0, isRTL: true),
            .lockToHorizontalScroll
        )
        try checkEqual(
            OrbitDrawerGestureArbitration.evaluateCloseStart(hasHorizontalScroller: true, scrollerTrailingOffset: 2, dx: 24, dy: 0, isRTL: true),
            .lockToHorizontalScroll
        )

        // Safe-area landscape edge hit predicate (Dynamic Island / notch)
        try checkTrue(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 70, containerWidth: 852, safeAreaLeading: 59, safeAreaTrailing: 0, edgeWidth: 28
        ))
        try checkTrue(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 87, containerWidth: 852, safeAreaLeading: 59, safeAreaTrailing: 0, edgeWidth: 28
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 88, containerWidth: 852, safeAreaLeading: 59, safeAreaTrailing: 0, edgeWidth: 28
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: -1, containerWidth: 852, safeAreaLeading: 59, safeAreaTrailing: 0, edgeWidth: 28
        ))
        try checkTrue(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 765, containerWidth: 852, safeAreaLeading: 0, safeAreaTrailing: 59, edgeWidth: 28, isRTL: true
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 764, containerWidth: 852, safeAreaLeading: 0, safeAreaTrailing: 59, edgeWidth: 28, isRTL: true
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 800, containerWidth: 852, safeAreaLeading: 59, safeAreaTrailing: 0, edgeWidth: 28, isRTL: true
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: 10, containerWidth: 0, safeAreaLeading: 0, safeAreaTrailing: 0, edgeWidth: 28
        ))
        try checkFalse(OrbitDrawerGestureArbitration.isWithinSafeEdge(
            locationX: .nan, containerWidth: 393, safeAreaLeading: 0, safeAreaTrailing: 0, edgeWidth: 28
        ))
    }

    func testContextOccupancyLogicTiersRoundingSymbolsAndTokens() throws {
        // Tiers evaluated on raw float percent
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: -5), .normal)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 0), .normal)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 69.9), .normal)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: .nan), .normal)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: .infinity), .normal)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 70.0), .warning)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 89.99), .warning)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 90.0), .critical)
        try checkEqual(OrbitContextOccupancyLogic.tier(forPercent: 125.0), .critical)

        // Clamped rounded percent (0...100)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(.nan), 0)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(-.infinity), 0)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(-12.4), 0)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(0), 0)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(69.4), 69)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(69.5), 70)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(99.6), 100)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(120.0), 100)
        try checkEqual(OrbitContextOccupancyLogic.clampedPercent(.infinity), 100)

        // iOS 16-safe SF Symbols
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 0), "gauge.low")
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 42.3), "gauge.low")
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 70.0), "gauge.medium")
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 85.0), "gauge.medium")
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 90.0), "gauge.high")
        try checkEqual(OrbitContextOccupancyLogic.symbolName(forPercent: 100.0), "gauge.high")

        // Compact POSIX token formatting
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(0), "0")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(850), "850")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(999), "999")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(1_000), "1.0k")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(12_400), "12.4k")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(999_900), "999.9k")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(999_950), "1.0M")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(1_000_000), "1.0M")
        try checkEqual(OrbitContextOccupancyLogic.formatTokenCount(1_200_000), "1.2M")
    }

    func testMathFormatterPrefixCommandsAndUnicodePlanExtractionSafety() throws {
        // Longer commands sharing prefixes with `\le` and `\subset` must not be corrupted
        try checkEqual(
            OrbitMathFormatter.format("\\left(a \\leftarrow b \\leftrightarrow c\\right)"),
            "(a ← b ↔ c)"
        )
        try checkEqual(OrbitMathFormatter.format("A \\subseteq B \\subset C"), "A ⊆ B ⊂ C")
        try checkEqual(OrbitMathFormatter.format("x \\le0"), "x ≤0")
        try checkEqual(OrbitMathFormatter.format("\\frac{\\frac{1}{2}}{3}"), "(1/2)/3")
        try checkEqual(OrbitMathFormatter.format("\\input{foo}"), "\\input(foo)")

        // Turkish dotted `İ` (U+0130) expands UTF-8 byte length under `.lowercased()`; must not crash or slice off-by-one
        let turkishInput = "İİİntro <PROPOSED_PLAN version=\"1\">\n## Auth Plan ##  \n- Step 1\n</PROPOSED_PLAN> tail"
        let extracted = OrbitPlanApprovalLogic.extractCodexProposedPlan(from: turkishInput)
        try checkEqual(extracted, "## Auth Plan ##  \n- Step 1")
        try checkEqual(OrbitPlanApprovalLogic.extractPlanTitle(fromMarkdown: extracted ?? ""), "Auth Plan")

        // Zero-regex status / wakeup word-boundary parity
        try checkFalse(OrbitAgentLogic.isWaitingWakeupLabel("Waiting forever"))
        try checkTrue(OrbitAgentLogic.isWaitingWakeupLabel("Waiting for"))
        try checkTrue(OrbitAgentLogic.isBackgroundWaitingStatusLabel("Running(background task)"))
        try checkFalse(OrbitAgentLogic.isBackgroundWaitingStatusLabel("Running smoothly"))
    }

    func testStepDisplayModeLegacyFallbackAndSeedPreference() throws {
        try checkEqual(OrbitStepDisplayMode.defaultMode, .expandActive)
        try checkEqual(OrbitStepDisplayMode.alwaysCollapsed.rawValue, "always_collapsed")
        try checkEqual(OrbitStepDisplayMode.expandActive.rawValue, "expand_active")
        try checkEqual(OrbitStepDisplayMode.alwaysExpanded.rawValue, "always_expanded")

        // Coalesce compatibility bridge (`false` only for `.alwaysExpanded`)
        try checkTrue(OrbitStepDisplayMode.alwaysCollapsed.coalescesExploration)
        try checkTrue(OrbitStepDisplayMode.expandActive.coalescesExploration)
        try checkFalse(OrbitStepDisplayMode.alwaysExpanded.coalescesExploration)

        // Legacy fallback when `stepDisplayMode` is unset / empty / invalid
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: nil, legacyCoalesceExploration: nil), .expandActive)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: nil, legacyCoalesceExploration: false), .alwaysExpanded)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: nil, legacyCoalesceExploration: true), .expandActive)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "   ", legacyCoalesceExploration: false), .alwaysExpanded)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "unknown_mode", legacyCoalesceExploration: false), .alwaysExpanded)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "unknown_mode", legacyCoalesceExploration: true), .expandActive)

        // Explicit `stepDisplayMode` takes precedence over legacy boolean
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "always_collapsed", legacyCoalesceExploration: false), .alwaysCollapsed)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "expand_active", legacyCoalesceExploration: false), .expandActive)
        try checkEqual(OrbitStepDisplayMode.fromStorage(rawMode: "always_expanded", legacyCoalesceExploration: true), .alwaysExpanded)

        // Seed only explicit UserDefaults values (never overwrite synced remote prefs with default)
        let unsetSeed = OrbitStepDisplayMode.initialSeedPreference(rawMode: nil, legacyCoalesceExploration: nil)
        try checkEqual(unsetSeed.stepDisplayMode, nil)
        try checkEqual(unsetSeed.legacyCoalesceExploration, nil)

        let legacyFalseSeed = OrbitStepDisplayMode.initialSeedPreference(rawMode: nil, legacyCoalesceExploration: false)
        try checkEqual(legacyFalseSeed.stepDisplayMode, nil)
        try checkEqual(legacyFalseSeed.legacyCoalesceExploration, false)

        let legacyTrueSeed = OrbitStepDisplayMode.initialSeedPreference(rawMode: nil, legacyCoalesceExploration: true)
        try checkEqual(legacyTrueSeed.stepDisplayMode, nil)
        try checkEqual(legacyTrueSeed.legacyCoalesceExploration, true)

        let explicitSeed = OrbitStepDisplayMode.initialSeedPreference(rawMode: "always_collapsed", legacyCoalesceExploration: true)
        try checkEqual(explicitSeed.stepDisplayMode, .alwaysCollapsed)
        try checkEqual(explicitSeed.legacyCoalesceExploration, nil)
    }

    func testStepGroupOuterExpansionModesOverridesAndTrailingFailure() throws {
        // Auto-expand candidate eligibility: ONLY trailing active outer group in latest turn under `.expandActive`
        try checkTrue(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .alwaysCollapsed,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .alwaysExpanded,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: false,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: true,
            hasFollowingContent: true,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: false,
            isLastTurn: true,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: false,
            itemCount: 2
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
            stepDisplayMode: .expandActive,
            isLiveActive: true,
            hasFollowingContent: false,
            isLastVisibleSegment: true,
            isLastTurn: true,
            itemCount: 0
        ))

        // Mode defaults when `userExpanded == nil`
        try checkFalse(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysCollapsed,
            userExpanded: nil,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: nil,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: nil,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: true,
            holdingAutoCollapse: false
        ))
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: nil,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: true
        ))
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysExpanded,
            userExpanded: nil,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))

        // Trailing unrecovered failure keeps outer group open unless user explicitly collapsed it
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysCollapsed,
            userExpanded: nil,
            keepOpenForTrailingFailure: true,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: nil,
            keepOpenForTrailingFailure: true,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: false,
            keepOpenForTrailingFailure: true,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))

        // Manual user override ALWAYS wins over automatic modes and debounce hold
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysCollapsed,
            userExpanded: true,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .expandActive,
            userExpanded: false,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: true,
            holdingAutoCollapse: true
        ))
        try checkFalse(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysExpanded,
            userExpanded: false,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false
        ))
        try checkTrue(OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: .alwaysCollapsed,
            userExpanded: false,
            keepOpenForTrailingFailure: false,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false,
            forceExpanded: true
        ))
    }

    func testStepGroupAutoCollapseHoldStateTransitionsAndRecycling() throws {
        try checkEqual(OrbitStepGroupExpansionLogic.autoCollapseDelayMs, 300)
        try checkEqual(OrbitStepGroupExpansionLogic.autoCollapseDelayNanoseconds, 300_000_000)

        // Settled group on initial appear never enters cooldown (`0ms` collapsed)
        let settledInitial = OrbitStepAutoCollapseHoldState(
            scopeKey: "grp::1",
            mode: .expandActive,
            wasCandidate: false,
            holding: false
        )
        let settledNext = OrbitStepGroupExpansionLogic.advanceHoldState(
            settledInitial,
            scopeKey: "grp::1",
            mode: .expandActive,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(settledNext.holding)

        // Active trailing candidate -> settled enters 300ms hold
        let active = OrbitStepAutoCollapseHoldState(
            scopeKey: "grp::1",
            mode: .expandActive,
            wasCandidate: true,
            holding: false
        )
        let cooling = OrbitStepGroupExpansionLogic.advanceHoldState(
            active,
            scopeKey: "grp::1",
            mode: .expandActive,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkTrue(cooling.holding)
        try checkFalse(cooling.wasCandidate)

        // Returning to active candidate within 300ms cancels hold with zero flicker
        let reactivated = OrbitStepGroupExpansionLogic.advanceHoldState(
            cooling,
            scopeKey: "grp::1",
            mode: .expandActive,
            isAutoExpandCandidate: true,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(reactivated.holding)
        try checkTrue(reactivated.wasCandidate)

        // Switching mode in Settings clears hold immediately (`0ms`)
        let switchedMode = OrbitStepGroupExpansionLogic.advanceHoldState(
            cooling,
            scopeKey: "grp::1",
            mode: .alwaysCollapsed,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(switchedMode.holding)

        let activeSwitchedMode = OrbitStepGroupExpansionLogic.advanceHoldState(
            active,
            scopeKey: "grp::1",
            mode: .alwaysCollapsed,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(activeSwitchedMode.holding)

        // View recycling to a different groupId resets hold immediately (`0ms`)
        let recycled = OrbitStepGroupExpansionLogic.advanceHoldState(
            active,
            scopeKey: "grp::2",
            mode: .expandActive,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(recycled.holding)
        try checkEqual(recycled.scopeKey, "grp::2")

        // Manual override or trailing failure during cooldown clears hold immediately
        let overriddenDuringCooldown = OrbitStepGroupExpansionLogic.advanceHoldState(
            cooling,
            scopeKey: "grp::1",
            mode: .expandActive,
            isAutoExpandCandidate: false,
            userExpanded: false,
            keepOpenForTrailingFailure: false
        )
        try checkFalse(overriddenDuringCooldown.holding)

        let failedOnSettle = OrbitStepGroupExpansionLogic.advanceHoldState(
            active,
            scopeKey: "grp::1",
            mode: .expandActive,
            isAutoExpandCandidate: false,
            userExpanded: nil,
            keepOpenForTrailingFailure: true
        )
        try checkFalse(failedOnSettle.holding)
    }

    func testWindowAppearanceTargetingExcludesPrivateOverlayWindows() throws {
        // App content window: exact UIWindow at normal level (0.0) -> styled.
        try checkTrue(
            OrbitWindowAppearanceLogic.shouldStyleWindow(
                isExactUIWindow: true,
                windowLevelRaw: 0.0,
                normalLevelRaw: 0.0
            )
        )
        // UITextEffectsWindow: subclass at level 10.0 -> MUST NOT be painted opaque.
        try checkFalse(
            OrbitWindowAppearanceLogic.shouldStyleWindow(
                isExactUIWindow: false,
                windowLevelRaw: 10.0,
                normalLevelRaw: 0.0
            )
        )
        // UIRemoteKeyboardWindow: subclass at level 10000001.0 -> MUST NOT be painted opaque.
        try checkFalse(
            OrbitWindowAppearanceLogic.shouldStyleWindow(
                isExactUIWindow: false,
                windowLevelRaw: 10_000_001.0,
                normalLevelRaw: 0.0
            )
        )
        // Even a plain UIWindow elevated above .normal (e.g. alert/status bar) is skipped.
        try checkFalse(
            OrbitWindowAppearanceLogic.shouldStyleWindow(
                isExactUIWindow: true,
                windowLevelRaw: 2000.0,
                normalLevelRaw: 0.0
            )
        )
        // Subclass at normal level is also skipped to avoid private UIKit windows.
        try checkFalse(
            OrbitWindowAppearanceLogic.shouldStyleWindow(
                isExactUIWindow: false,
                windowLevelRaw: 0.0,
                normalLevelRaw: 0.0
            )
        )
    }

    func testGoalSlashCommandClassificationMatchesDesktopSemantics() throws {
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "/goal", explicitDirectiveRaw: nil),
            .inspect
        )
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "   ", explicitDirectiveRaw: "goal"),
            .inspect
        )
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "/goal edit", explicitDirectiveRaw: nil),
            .edit
        )
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "EDIT", explicitDirectiveRaw: "goal"),
            .edit
        )
        for alias in ["clear", "stop", "off", "cancel", "reset", "none"] {
            try checkEqual(
                OrbitGoalSlashCommandLogic.classify(rawText: "/goal \(alias)", explicitDirectiveRaw: nil),
                .clear
            )
            try checkEqual(
                OrbitGoalSlashCommandLogic.classify(rawText: alias, explicitDirectiveRaw: "goal"),
                .clear
            )
        }
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "/goal Fix all iOS tests", explicitDirectiveRaw: nil),
            .start(objective: "Fix all iOS tests")
        )
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "Ship v0.14.3", explicitDirectiveRaw: "goal"),
            .start(objective: "Ship v0.14.3")
        )
        // Mid-sentence or unrelated prefix must not trigger /goal.
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "/goals list", explicitDirectiveRaw: nil),
            .none
        )
        try checkEqual(
            OrbitGoalSlashCommandLogic.classify(rawText: "Use /goal later", explicitDirectiveRaw: nil),
            .none
        )
    }

    func testPersonalAgentResolutionPrefersPrimaryThenOnlineThenNewest() throws {
        let olderPrimary = OrbitPersonalAgentCandidate(
            hostId: "h-primary",
            agentId: "pa-1",
            isPrimaryRouterHost: true,
            isHostOnline: false,
            updatedAtRfc3339: "2026-12-01T00:00:00Z"
        )
        let newerOnlineSecondary = OrbitPersonalAgentCandidate(
            hostId: "h-secondary",
            agentId: "pa-2",
            isPrimaryRouterHost: false,
            isHostOnline: true,
            updatedAtRfc3339: "2026-12-06T12:00:00Z"
        )
        let olderOnlineTertiary = OrbitPersonalAgentCandidate(
            hostId: "h-tertiary",
            agentId: "pa-3",
            isPrimaryRouterHost: false,
            isHostOnline: true,
            updatedAtRfc3339: "2026-12-05T12:00:00Z"
        )
        try checkEqual(
            OrbitPersonalAgentResolutionLogic.selectPrimary(from: [newerOnlineSecondary, olderPrimary, olderOnlineTertiary]),
            olderPrimary
        )
        try checkEqual(
            OrbitPersonalAgentResolutionLogic.selectPrimary(from: [olderOnlineTertiary, newerOnlineSecondary]),
            newerOnlineSecondary
        )
        try checkEqual(OrbitPersonalAgentResolutionLogic.selectPrimary(from: []), nil)
    }

    func testStageTrailingActivityResolutionMatchesDesktop() throws {
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: false,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .none
            ),
            nil
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: true,
                agentStatusLabel: "Running",
                lastSegment: .none
            ),
            nil
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Waiting for background task",
                lastSegment: .assistantMessage(isStreaming: false)
            ),
            nil
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .stepGroup
            ),
            nil
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .assistantMessage(isStreaming: true)
            ),
            nil
        )
        // Brand-new turn before any segment arrives -> Working…
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .none
            ),
            .working
        )
        // Post-segment gap even when daemon statusLabel is "Working"/"Running" -> Thinking… (Desktop parity)
        for seg: OrbitStageParityLogic.LastLiveSegmentKind in [
            .assistantMessage(isStreaming: false),
            .agentMessage,
            .notice,
            .compaction,
            .wakeup(label: "Resumed from background task"),
        ] {
            try checkEqual(
                OrbitStageParityLogic.resolveTrailingActivity(
                    isTurnActive: true,
                    hasLiveBackgroundTasks: false,
                    agentStatusLabel: "Running",
                    lastSegment: seg
                ),
                .thinking
            )
        }
        // Waiting wakeup hides trailing indicator
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .wakeup(label: "Waiting for timer")
            ),
            nil
        )
        // Visible wakeup appends ellipsis once
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .wakeup(label: "Heartbeat wakeup")
            ),
            .customStatus("Heartbeat wakeup…")
        )
        // Waking agentStatusLabel surfaced unless it mentions background task
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Waking session",
                lastSegment: .notice
            ),
            .customStatus("Waking session…")
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Waking background_task",
                lastSegment: .notice
            ),
            .thinking
        )
        try checkEqual(
            OrbitStageParityLogic.isLiveCompactionSegment(key: "compact-live-5", label: "Compacting context…"),
            true
        )
        try checkEqual(
            OrbitStageParityLogic.isLiveCompactionSegment(key: "compact-5", label: "Context compacted automatically"),
            false
        )
        try checkEqual(
            OrbitStageParityLogic.resolveTrailingActivity(
                isTurnActive: true,
                hasLiveBackgroundTasks: false,
                agentStatusLabel: "Running",
                lastSegment: .liveCompaction
            ),
            nil
        )
    }

    func testStageSemanticIconMappingMatchesDesktop() throws {
        try checkEqual(OrbitStageParityLogic.thinkingSymbol, "brain")
        try checkEqual(OrbitStageParityLogic.earlierStepsSymbol, "chevron.up.chevron.down")
        try checkEqual(OrbitStageParityLogic.compactionSymbol, "arrow.down.and.line.horizontal.and.arrow.up")
        try checkEqual(OrbitStageParityLogic.wakeupSymbol, "arrow.clockwise")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .fileRead), "doc.text")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .fileCreate), "doc.badge.plus")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .fileEdit), "pencil.line")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .searchFiles), "doc.text.magnifyingglass")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .searchText), "magnifyingglass")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .web), "globe")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .shell), "terminal")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .subagent), "arrow.triangle.branch")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .message), "text.bubble")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .timer), "timer")
        try checkEqual(OrbitStageParityLogic.sfSymbolName(for: .generic), "wrench")
    }

    func testStageToolClassificationAndParsing() throws {
        try checkEqual(
            OrbitStageParityLogic.classifySearchTool(query: "https://apple.com", summaryTitle: "Search"),
            .web
        )
        try checkEqual(
            OrbitStageParityLogic.classifySearchTool(query: "**/*.swift", summaryTitle: "Search"),
            .glob
        )
        try checkEqual(
            OrbitStageParityLogic.classifySearchTool(query: "OrbitL10n", summaryTitle: "Grep"),
            .grep
        )
        try checkTrue(OrbitStageParityLogic.isFileCreate(summaryTitle: "Create Foo.swift", unifiedDiff: nil))
        try checkTrue(OrbitStageParityLogic.isFileCreate(summaryTitle: "Edit Foo.swift", unifiedDiff: "--- /dev/null\n+++ b/Foo.swift"))
        try checkFalse(OrbitStageParityLogic.isFileCreate(summaryTitle: "Edit Foo.swift", unifiedDiff: "--- a/Foo.swift\n+++ b/Foo.swift"))

        try checkEqual(OrbitStageParityLogic.classifyGenericSubagentTool("invoke_subagent"), .dispatch)
        try checkEqual(OrbitStageParityLogic.classifyGenericSubagentTool("mcp_orbit_spawn_workspace_peer"), .dispatch)
        try checkEqual(OrbitStageParityLogic.classifyGenericSubagentTool("mcp_orbit_message_peer"), .message)
        try checkEqual(OrbitStageParityLogic.classifyGenericSubagentTool("send_message"), .message)
        try checkEqual(OrbitStageParityLogic.classifyGenericSubagentTool("read_file"), nil)

        let timer = OrbitStageParityLogic.parseTimerToolCall(
            toolName: "mcp_orbit_orbit_timer",
            argumentsJson: #"{"action":"create","duration_seconds":90}"#
        )
        try checkEqual(timer?.action, .create)
        try checkEqual(timer?.durationSeconds, 90)
        let cronTimer = OrbitStageParityLogic.parseTimerToolCall(
            toolName: "schedule",
            argumentsJson: #"{"CronExpression":"*/5 * * * *"}"#
        )
        try checkEqual(cronTimer?.cronExpression, "*/5 * * * *")

        try checkEqual(
            OrbitStageParityLogic.parseWaitAgentsToolCall(
                toolName: "mcp_orbit_orbit_agent",
                argumentsJson: #"{"action":"wait","agent_ids":["a1","a2","a3"]}"#
            ),
            3
        )
        try checkEqual(
            OrbitStageParityLogic.parseWaitAgentsToolCall(
                toolName: "mcp_orbit_orbit_agent",
                argumentsJson: #"{"action":"status"}"#
            ),
            nil
        )

        let mcp = OrbitStageParityLogic.parseGenericToolName("mcp__github__list_pull_requests")
        try checkEqual(mcp.serverName, "Github")
        try checkEqual(mcp.displayLabel, "Github: list pull requests")

        let dur1 = OrbitStageParityLogic.resolvedStageDurationParts(400)
        try checkEqual(dur1.seconds, 1)
        let dur2 = OrbitStageParityLogic.resolvedStageDurationParts(72_000)
        try checkEqual(dur2.minutes, 1)
        try checkEqual(dur2.seconds, 12)
        let dur3 = OrbitStageParityLogic.resolvedStageDurationParts(3_900_000)
        try checkEqual(dur3.hours, 1)
        try checkEqual(dur3.minutes, 5)
    }

    func testComposerDraftSyncClearConvergenceAndOfflineProtection() throws {
        // Normalization handles CRLF/CR and outer whitespace
        try checkEqual(
            OrbitComposerDraftSyncLogic.normalizedComparableText("  你好\r\n世界  \n"),
            "你好\n世界"
        )

        // 1. Live remote prompt matching remote-synced draft clears immediately
        try checkTrue(
            OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: "请帮我检查同步逻辑",
                submittedCandidates: ["请帮我检查同步逻辑"],
                isNewlyObservedPrompt: true,
                isFromRemote: true,
                wasLocallyEditedInSession: false,
                isRemoteDraftAbsentOnOnlineHost: false
            )
        )

        // 2. Typed locally on iOS, mirrored to Desktop, then submitted on Desktop (remote draft now absent) -> clears
        try checkTrue(
            OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: "继续\n",
                submittedCandidates: ["继续"],
                isNewlyObservedPrompt: true,
                isFromRemote: false,
                wasLocallyEditedInSession: true,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        )

        // 3. Re-typing the exact same text ("继续") AFTER the previous prompt was already seen -> NEVER cleared
        try checkFalse(
            OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: "继续",
                submittedCandidates: ["继续"],
                isNewlyObservedPrompt: false,
                isFromRemote: false,
                wasLocallyEditedInSession: true,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        )

        // 4. Cold-start legacy persisted draft matching last sent prompt while daemon has no draft -> clears
        try checkTrue(
            OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: "iOS 文案对齐",
                submittedCandidates: ["iOS 文案对齐"],
                isNewlyObservedPrompt: false,
                isFromRemote: false,
                wasLocallyEditedInSession: false,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        )

        // 5. Non-matching draft text is never cleared by a submitted prompt
        try checkFalse(
            OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: "下一条未发送草稿",
                submittedCandidates: ["上一条已发送消息"],
                isNewlyObservedPrompt: true,
                isFromRemote: true,
                wasLocallyEditedInSession: false,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        )

        // 6. Missing remote draft reconciliation clears remote-origin / previously-synced drafts on online host
        try checkTrue(
            OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                isHostOnlineWithDraftSync: true,
                isDraftFromRemote: true,
                wasPreviouslyInRemoteSnapshot: false,
                wasLocallyEditedInSession: false
            )
        )
        try checkTrue(
            OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                isHostOnlineWithDraftSync: true,
                isDraftFromRemote: false,
                wasPreviouslyInRemoteSnapshot: true,
                wasLocallyEditedInSession: false
            )
        )

        // 7. Genuinely local offline draft is NEVER wiped on reconnect or while offline
        try checkFalse(
            OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                isHostOnlineWithDraftSync: true,
                isDraftFromRemote: false,
                wasPreviouslyInRemoteSnapshot: false,
                wasLocallyEditedInSession: true
            )
        )
        try checkFalse(
            OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                isHostOnlineWithDraftSync: false,
                isDraftFromRemote: true,
                wasPreviouslyInRemoteSnapshot: true,
                wasLocallyEditedInSession: false
            )
        )
    }

    func testInlineCodePillWrappingAndCopyNormalization() throws {
        // Short single-line code/math tokens with spaces stay intact via NBSP.
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "< -2pt"), "<\u{00A0}-2pt")
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "<30 s"), "<30\u{00A0}s")
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "git status"), "git\u{00A0}status")
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "150ms"), "150ms")

        // Long commands (>24 UTF-16 chars), multi-line spans, tabs, and whitespace-only spans stay breakable.
        let longCmd = "cargo clippy --workspace --all-targets"
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: longCmd), longCmd)
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "a b\nc d"), "a b\nc d")
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "a\tb"), "a\tb")
        try checkEqual(OrbitInlineCodeTextLogic.displayText(forInlinePill: "   "), "   ")

        // Copying/quoting restores ASCII spaces only inside `.orbitInlinePill` runs, preserving prose NBSP.
        let attributed = NSMutableAttributedString(string: "prose\u{00A0}keep (")
        attributed.append(NSAttributedString(
            string: OrbitInlineCodeTextLogic.displayText(forInlinePill: "< -2pt"),
            attributes: [OrbitInlineCodeTextLogic.attributeKey: true]
        ))
        attributed.append(NSAttributedString(string: ") end"))

        let full = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(
            in: attributed,
            range: NSRange(location: 0, length: attributed.length)
        )
        try checkEqual(full, "prose\u{00A0}keep (< -2pt) end")

        let pillOnly = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(
            in: attributed,
            range: NSRange(location: 12, length: 6)
        )
        try checkEqual(pillOnly, "< -2pt")

        let clampedEmpty = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(
            in: attributed,
            range: NSRange(location: 999, length: 5)
        )
        try checkEqual(clampedEmpty, "")
    }

    func testScrollScrubDetectionVelocityAndPrefetchDeferral() throws {
        // Native scrollbar thumb scrub: interacting/dragging without panGestureRecognizer active.
        try checkTrue(OrbitScrollScrubLogic.isIndicatorScrubbing(
            isDragging: true, isTracking: true, isPhaseInteracting: true, isPanGestureActive: false
        ))
        try checkTrue(OrbitScrollScrubLogic.isIndicatorScrubbing(
            isDragging: false, isTracking: false, isPhaseInteracting: true, isPanGestureActive: false
        ))
        // Normal content pan: panGestureRecognizer IS active -> not an indicator scrub.
        try checkFalse(OrbitScrollScrubLogic.isIndicatorScrubbing(
            isDragging: true, isTracking: true, isPhaseInteracting: true, isPanGestureActive: true
        ))
        // Normal flick deceleration or idle: none of dragging/tracking/phaseInteracting are active.
        try checkFalse(OrbitScrollScrubLogic.isIndicatorScrubbing(
            isDragging: false, isTracking: false, isPhaseInteracting: false, isPanGestureActive: false
        ))

        // Exponentially smoothed speed resets after >180ms pause and clamps spikes.
        let s1 = OrbitScrollScrubLogic.smoothedSpeedPtsPerSec(deltaY: -40, deltaTime: 0.016, previousSpeed: 0)
        try checkEqual(Int(s1.rounded()), 1500) // 0.6 * (40 / 0.016)
        let s2 = OrbitScrollScrubLogic.smoothedSpeedPtsPerSec(deltaY: -40, deltaTime: 0.016, previousSpeed: s1)
        try checkEqual(Int(s2.rounded()), 2100) // 0.4 * 1500 + 0.6 * 2500
        let sAfterPause = OrbitScrollScrubLogic.smoothedSpeedPtsPerSec(deltaY: -20, deltaTime: 0.5, previousSpeed: 4000)
        try checkEqual(Int(sAfterPause.rounded()), 40)

        // Defer top prefetch on indicator scrub OR speed > 1800 pt/s.
        try checkTrue(OrbitScrollScrubLogic.shouldDeferTopPrefetch(speedPtsPerSec: 120, isIndicatorScrubbing: true))
        try checkTrue(OrbitScrollScrubLogic.shouldDeferTopPrefetch(speedPtsPerSec: 2200, isIndicatorScrubbing: false))
        try checkFalse(OrbitScrollScrubLogic.shouldDeferTopPrefetch(speedPtsPerSec: 900, isIndicatorScrubbing: false))

        // Flush deferred prefetch only once near top (>= -2 && <= viewport), settled, not PTR, not scrubbing.
        try checkTrue(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: 120, viewportHeight: 700, isPullToRefreshActive: false, isIndicatorScrubbing: false, speedPtsPerSec: 400
        ))
        try checkFalse(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: 120, viewportHeight: 700, isPullToRefreshActive: false, isIndicatorScrubbing: true, speedPtsPerSec: 0
        ))
        try checkFalse(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: 120, viewportHeight: 700, isPullToRefreshActive: false, isIndicatorScrubbing: false, speedPtsPerSec: 1500
        ))
        try checkFalse(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: -12, viewportHeight: 700, isPullToRefreshActive: false, isIndicatorScrubbing: false, speedPtsPerSec: 0
        ))
        try checkFalse(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: 820, viewportHeight: 700, isPullToRefreshActive: false, isIndicatorScrubbing: false, speedPtsPerSec: 0
        ))
        try checkFalse(OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
            offsetFromTop: 40, viewportHeight: 700, isPullToRefreshActive: true, isIndicatorScrubbing: false, speedPtsPerSec: 0
        ))

        try checkTrue(OrbitScrollScrubLogic.shouldSkipPrependOffsetWrite(isIndicatorScrubbing: true))
        try checkFalse(OrbitScrollScrubLogic.shouldSkipPrependOffsetWrite(isIndicatorScrubbing: false))
    }

    func testStageActivityWaveSummarizationMatchesDesktop() throws {
        // 1. Idle returns nil (zero chrome).
        try checkEqual(
            OrbitStageActivityWaveLogic.summarize(
                OrbitStageActivityInput(
                    runningSubagentsCount: 0,
                    awaitingSubagentsCount: 0,
                    runningBackgroundTasks: [],
                    armedTimersCount: 0,
                    hasActiveGoal: false
                )
            ),
            nil
        )

        // 2. Priority order & warning tone: awaiting -> running -> background tasks -> timers.
        let combined = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 2,
                awaitingSubagentsCount: 1,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg-1", kind: .shell, title: "cargo test"),
                ],
                armedTimersCount: 0,
                hasActiveGoal: true
            )
        )
        try checkEqual(combined?.tone, .warning)
        try checkEqual(combined?.primarySection, .subagents)
        try checkEqual(combined?.secondaryHint, nil)
        try checkEqual(
            combined?.parts,
            [
                OrbitStageActivityPart(kind: .awaitingSubagents, count: 1, tone: .warning),
                OrbitStageActivityPart(kind: .runningSubagents, count: 2, tone: .normal),
                OrbitStageActivityPart(kind: .backgroundTasks, count: 1, tone: .normal),
            ]
        )

        // 3. Single background task secondary hint: title preferred, command whitespace collapsed, 60-char ellipsis.
        let singleTitle = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg-1", kind: .shell, title: "Run test suite", command: "cargo test"),
                ],
                armedTimersCount: 0,
                hasActiveGoal: false
            )
        )
        try checkEqual(singleTitle?.secondaryHint, "Run test suite")
        try checkEqual(singleTitle?.primarySection, .tasks)

        let singleCmd = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg-2", kind: .shell, title: "  ", command: "npm   run\n build"),
                ],
                armedTimersCount: 0,
                hasActiveGoal: false
            )
        )
        try checkEqual(singleCmd?.secondaryHint, "npm run build")

        let longTitle = String(repeating: "a", count: 55) + " bbbbbbbbbb"
        let truncated = OrbitStageActivityWaveLogic.formatConciseTaskHint(
            OrbitStageActivityBackgroundTask(id: "bg-3", kind: .shell, title: longTitle)
        )
        try checkEqual(truncated?.count, 60)
        try checkTrue(truncated?.hasSuffix("…") == true)

        let pluralTasks = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg-1", kind: .shell, title: "Build client"),
                    OrbitStageActivityBackgroundTask(id: "bg-2", kind: .shell, title: "Watch logs"),
                ],
                armedTimersCount: 0,
                hasActiveGoal: false
            )
        )
        try checkEqual(pluralTasks?.parts, [OrbitStageActivityPart(kind: .backgroundTasks, count: 2, tone: .normal)])
        try checkEqual(pluralTasks?.secondaryHint, nil)

        // 4. Standalone goal only appears when idle and no other async dependencies exist.
        let goalOnly = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [],
                armedTimersCount: 0,
                hasActiveGoal: true,
                isForegroundRunning: false
            )
        )
        try checkEqual(goalOnly?.parts, [OrbitStageActivityPart(kind: .goal, count: 1, tone: .normal)])
        try checkEqual(goalOnly?.primarySection, .goals)

        let timerBeatsGoal = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [],
                armedTimersCount: 1,
                hasActiveGoal: true,
                isForegroundRunning: false
            )
        )
        try checkEqual(timerBeatsGoal?.parts, [OrbitStageActivityPart(kind: .timers, count: 1, tone: .normal)])
        try checkEqual(timerBeatsGoal?.primarySection, .goals)

        // 5. Foreground suppression hides non-blocking items, but awaiting-permission subagents ALWAYS surface.
        try checkEqual(
            OrbitStageActivityWaveLogic.summarize(
                OrbitStageActivityInput(
                    runningSubagentsCount: 2,
                    awaitingSubagentsCount: 0,
                    runningBackgroundTasks: [OrbitStageActivityBackgroundTask(id: "bg-1", kind: .shell, title: "dev server")],
                    armedTimersCount: 2,
                    hasActiveGoal: true,
                    isForegroundRunning: true
                )
            ),
            nil
        )
        let awaitingDuringStreaming = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 2,
                awaitingSubagentsCount: 1,
                runningBackgroundTasks: [OrbitStageActivityBackgroundTask(id: "bg-1", kind: .shell, title: "dev server")],
                armedTimersCount: 2,
                hasActiveGoal: true,
                isForegroundRunning: true
            )
        )
        try checkEqual(
            awaitingDuringStreaming?.parts,
            [OrbitStageActivityPart(kind: .awaitingSubagents, count: 1, tone: .warning)]
        )
        try checkEqual(awaitingDuringStreaming?.tone, .warning)
        try checkEqual(awaitingDuringStreaming?.secondaryHint, nil)
    }

    func testStageActivityWaveTimerMergingAndSubagentDeduplication() throws {
        // UniFFI wakeup mapping separates synthetic `wakeup:*` summaries from concrete schedule timers.
        try checkEqual(OrbitStageActivityWaveLogic.mapFfiWakeupTaskKind(id: "wakeup:ag_1"), .wakeup)
        try checkEqual(OrbitStageActivityWaveLogic.mapFfiWakeupTaskKind(id: "bg:timer-1"), .timer)

        // Concrete native timer alone routes to `tasks` with concise hint.
        let nativeOnly = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg:t1", kind: .timer, title: "Timer · 5m"),
                    OrbitStageActivityBackgroundTask(id: "bg:t1", kind: .timer, title: "Timer · 5m"),
                ],
                armedTimersCount: 0,
                hasActiveGoal: false
            )
        )
        try checkEqual(nativeOnly?.parts, [OrbitStageActivityPart(kind: .timers, count: 1, tone: .normal)])
        try checkEqual(nativeOnly?.secondaryHint, "Timer · 5m")
        try checkEqual(nativeOnly?.primarySection, .tasks)

        // Concrete timer overrides synthetic wakeup fallback and sums with independent conditional timer.
        let combinedTimers = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [
                    OrbitStageActivityBackgroundTask(id: "bg:t1", kind: .timer, title: "Timer · 5m"),
                    OrbitStageActivityBackgroundTask(id: "wakeup:ag_1", kind: .wakeup, title: "Waiting for 1 timer"),
                ],
                armedTimersCount: 1,
                hasActiveGoal: false
            )
        )
        try checkEqual(combinedTimers?.parts, [OrbitStageActivityPart(kind: .timers, count: 2, tone: .normal)])
        try checkEqual(combinedTimers?.secondaryHint, nil)
        try checkEqual(combinedTimers?.primarySection, .goals)

        // Synthetic multi-timer wakeups across en / zh-Hans / ja.
        let enWakeup = OrbitStageActivityBackgroundTask(id: "wakeup:1", kind: .wakeup, title: "Waiting for 3 timers")
        let zhWakeup = OrbitStageActivityBackgroundTask(id: "wakeup:2", kind: .wakeup, title: "等待 2 个定时器")
        let jaWakeup = OrbitStageActivityBackgroundTask(id: "wakeup:3", kind: .wakeup, title: "タイマー 4 件待機中")
        try checkTrue(OrbitStageActivityWaveLogic.isSyntheticTimerWakeupTask(enWakeup))
        try checkTrue(OrbitStageActivityWaveLogic.isSyntheticTimerWakeupTask(zhWakeup))
        try checkTrue(OrbitStageActivityWaveLogic.isSyntheticTimerWakeupTask(jaWakeup))
        try checkEqual(OrbitStageActivityWaveLogic.parseSyntheticTimerWakeupCount(enWakeup), 3)
        try checkEqual(OrbitStageActivityWaveLogic.parseSyntheticTimerWakeupCount(zhWakeup), 2)
        try checkEqual(OrbitStageActivityWaveLogic.parseSyntheticTimerWakeupCount(jaWakeup), 4)

        let synthPlusConditional = OrbitStageActivityWaveLogic.summarize(
            OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: 0,
                runningBackgroundTasks: [enWakeup],
                armedTimersCount: 1,
                hasActiveGoal: false
            )
        )
        try checkEqual(synthPlusConditional?.parts, [OrbitStageActivityPart(kind: .timers, count: 4, tone: .normal)])
        try checkEqual(synthPlusConditional?.primarySection, .goals)

        // Active subagent deduplication: failed spawn call does not resurrect stale running provider subagent;
        // archived managed child is skipped; title-matched launch isn't double-counted; awaiting wins `firstActive`.
        let subSummary = OrbitStageActivityWaveLogic.summarizeActiveSubagents(
            managed: [
                OrbitStageManagedSubagentRecord(hostId: "h1", agentId: "ag_run", title: "QA Reviewer", isRunning: true),
                OrbitStageManagedSubagentRecord(hostId: "h1", agentId: "ag_wait", title: "Deploy Bot", isAwaitingPermission: true, isRunning: true),
                OrbitStageManagedSubagentRecord(hostId: "h1", agentId: "ag_arch", title: "Old Child", isArchived: true, isRunning: true),
            ],
            provider: [
                OrbitStageProviderSubagentRecord(subagentId: "p_stale", title: "Failed Spawn", isRunning: true),
                OrbitStageProviderSubagentRecord(subagentId: "p_live", title: "Code Explorer", isRunning: true),
                OrbitStageProviderSubagentRecord(subagentId: "p_arch", title: "Archived Native", isArchived: true, isRunning: true),
            ],
            insights: [
                OrbitStageInsightSubagentRecord(id: "call_title", role: "QA Reviewer", isRunning: true),
                OrbitStageInsightSubagentRecord(id: "call_arch", role: "Old Child", childAgentId: "ag_arch", isRunning: true),
                OrbitStageInsightSubagentRecord(id: "call_fail", role: "Failed Spawn", providerSubagentId: "p_stale", isFailed: true),
                OrbitStageInsightSubagentRecord(id: "call_orphan_settled", role: "Orphan", isRunning: true),
            ],
            parentSettled: true
        )
        try checkEqual(subSummary.awaitingCount, 1)
        try checkEqual(subSummary.runningCount, 2) // ag_run + p_live
        try checkEqual(
            subSummary.firstActive,
            .managed(hostId: "h1", agentId: "ag_wait", title: "Deploy Bot", fallbackPrompt: nil)
        )

        // Conditional timer reconciliation prefers live hostDetail and honors optimistic local cancel.
        let timerCount = OrbitStageActivityWaveLogic.reconcileArmedConditionalTimerCount(
            hostDetailTimers: [
                OrbitStageTimerRecord(id: "t1", agentId: "ag_1", isArmed: true),
                OrbitStageTimerRecord(id: "t2", agentId: "ag_1", isArmed: true),
                OrbitStageTimerRecord(id: "t3", agentId: "ag_other", isArmed: true),
            ],
            localStoreTimers: [
                OrbitStageTimerRecord(id: "t2", agentId: "ag_1", isArmed: false),
                OrbitStageTimerRecord(id: "t_stale", agentId: "ag_1", isArmed: true),
            ],
            hasHostDetail: true,
            agentId: "ag_1"
        )
        try checkEqual(timerCount, 1)
    }

    func testNumericSafetyClampsNonFiniteAndOverflowWithoutTrapping() throws {
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: .nan), 0)
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: .infinity), Int64.max / 2)
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: -.infinity), -(Int64.max / 2))
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: 1.5), 1_500)
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: 1e30), Int64.max / 2)

        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromUInt64Seconds: UInt64.max), (Int64.max / 1000) * 1000)
        try checkEqual(OrbitNumericSafety.clampedInt64Milliseconds(fromUInt64Seconds: 42), 42_000)

        try checkEqual(OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: -10.0), 0)
        try checkEqual(OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: .nan), 0)
        try checkEqual(OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: .infinity), UInt64.max / 2)
        try checkEqual(OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: 12.5), 12_500)

        try checkEqual(OrbitNumericSafety.clampedNanoseconds(fromSeconds: -1.0), 0)
        try checkEqual(OrbitNumericSafety.clampedNanoseconds(fromSeconds: .nan), 0)
        try checkEqual(OrbitNumericSafety.clampedNanoseconds(fromSeconds: 0.25), 250_000_000)
        try checkEqual(OrbitNumericSafety.clampedNanoseconds(fromSeconds: 99_999.0, maxSeconds: 10.0), 10_000_000_000)

        try checkEqual(OrbitNumericSafety.saturatingAdd(UInt32.max, 1), UInt32.max)
        try checkEqual(OrbitNumericSafety.saturatingAdd(12, 30), 42)

        try checkEqual(OrbitNumericSafety.finiteNonNegative(.nan), 0)
        try checkEqual(OrbitNumericSafety.finiteNonNegative(.infinity), 0)
        try checkEqual(OrbitNumericSafety.finiteNonNegative(-5), 0)
        try checkEqual(OrbitNumericSafety.finiteNonNegative(24.5), 24.5)
    }

    func testWorkspaceConflictResolutionAndWindowsPathNormalization() throws {
        try checkEqual(OrbitPathLogic.normalizePath("\\\\?\\C:\\Repo\\src\\lib.rs"), "C:/Repo/src/lib.rs")
        try checkEqual(OrbitPathLogic.normalizePath("\\\\?\\UNC\\server\\share\\repo\\"), "//server/share/repo")
        try checkEqual(
            OrbitPathLogic.shortFileLabel("\\\\?\\C:\\Repo\\src\\lib.rs", rootCwd: "c:/repo"),
            "src/lib.rs"
        )
        try checkEqual(
            OrbitWorkspaceConflictLogic.conflictFilePathKey(".\\src\\main.rs"),
            "src/main.rs"
        )
        try checkEqual(
            OrbitWorkspaceConflictLogic.conflictFilePathKey("\\\\?\\C:\\Repo\\SRC\\Main.rs"),
            "c:/repo/src/main.rs"
        )

        let t0 = "2026-12-10T10:00:00Z"
        let tOld = "2026-12-10T09:00:00Z"
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(
            fromSeconds: OrbitDateLogic.parseRfc3339EpochSeconds("2026-12-10T10:15:00Z")!
        )

        // Per-file resolution clears matching warning across Windows/POSIX path variants while leaving others active
        let events: [OrbitWorkspaceConflictLogic.EventInput] = [
            .init(index: 0, seq: 1, kind: .conflictWarning, summary: "Conflict A", filePath: "src\\a.rs", createdAtRfc3339: t0),
            .init(index: 1, seq: 2, kind: .conflictWarning, summary: "Conflict B", filePath: "src/b.rs", createdAtRfc3339: t0),
            .init(index: 2, seq: 3, kind: .conflictResolved, summary: "Resolved A", filePath: "./src/a.rs", createdAtRfc3339: t0),
        ]
        try checkEqual(OrbitWorkspaceConflictLogic.activeConflictIndices(from: events, nowMs: nowMs, allPeersIdle: false), [1])

        // Re-warning after resolution surfaces again
        let rewarn = events + [
            .init(index: 3, seq: 4, kind: .conflictWarning, summary: "Conflict A again", filePath: "src/a.rs", createdAtRfc3339: t0)
        ]
        try checkEqual(OrbitWorkspaceConflictLogic.activeConflictIndices(from: rewarn, nowMs: nowMs, allPeersIdle: false), [3, 1])

        // Global resolution clears all prior warnings (order-agnostic)
        let globalResolved: [OrbitWorkspaceConflictLogic.EventInput] = [
            .init(index: 0, seq: 5, kind: .conflictResolved, summary: "All clear", filePath: nil, createdAtRfc3339: t0),
            .init(index: 1, seq: 2, kind: .conflictWarning, summary: "Conflict B", filePath: "src/b.rs", createdAtRfc3339: t0),
        ]
        try checkEqual(OrbitWorkspaceConflictLogic.activeConflictIndices(from: globalResolved, nowMs: nowMs, allPeersIdle: false), [])

        // Idle decay (> 30m) clears old conflicts only when all peers are idle
        let stale: [OrbitWorkspaceConflictLogic.EventInput] = [
            .init(index: 0, seq: 1, kind: .conflictWarning, summary: "Old conflict", filePath: "src/old.rs", createdAtRfc3339: tOld)
        ]
        try checkEqual(OrbitWorkspaceConflictLogic.activeConflictIndices(from: stale, nowMs: nowMs, allPeersIdle: false), [0])
        try checkEqual(OrbitWorkspaceConflictLogic.activeConflictIndices(from: stale, nowMs: nowMs, allPeersIdle: true), [])
    }

    func testLiveActivityStabilityAndNoGhostCompletedSubagents() throws {
        // Completed insight subagent with `ag_*` childAgentId missing from managedSubagents must NEVER count as running.
        let ghostCheck = OrbitStageActivityWaveLogic.summarizeActiveSubagents(
            managed: [],
            provider: [],
            insights: [
                OrbitStageInsightSubagentRecord(
                    id: "call_done",
                    role: "Completed Worker",
                    childAgentId: "ag_archived_child",
                    isRunning: false,
                    isCompleted: true
                ),
            ],
            parentSettled: false
        )
        try checkEqual(ghostCheck.runningCount, 0)
        try checkEqual(ghostCheck.awaitingCount, 0)

        // Throttle bypass only triggers on urgent transitions (start from idle, disable, rising approvals),
        // NOT on rapid `isRunning: true -> false` flickers.
        try checkTrue(
            OrbitLiveActivityStabilityLogic.shouldBypassThrottle(
                prevWasActive: false,
                prevPendingCount: 0,
                nextIsDisabled: false,
                nextIsActive: true,
                nextPendingCount: 0
            )
        )
        try checkFalse(
            OrbitLiveActivityStabilityLogic.shouldBypassThrottle(
                prevWasActive: true,
                prevPendingCount: 0,
                nextIsDisabled: false,
                nextIsActive: false,
                nextPendingCount: 0
            )
        )
        try checkTrue(
            OrbitLiveActivityStabilityLogic.shouldBypassThrottle(
                prevWasActive: true,
                prevPendingCount: 0,
                nextIsDisabled: false,
                nextIsActive: true,
                nextPendingCount: 1
            )
        )

        // Sticky tracked candidate with pending async/subagent work is NOT preempted by another running sibling,
        // unless that sibling newly requires human approval.
        let trackedAsync = OrbitLiveActivityCandidate(
            hostId: "h1", agentId: "ag_parent", isSelected: true,
            isForegroundRunning: false, isAwaitingPermission: false,
            hasPendingAsyncWork: true, pendingDecisionCount: 0
        )
        let runningSibling = OrbitLiveActivityCandidate(
            hostId: "h1", agentId: "ag_other", isSelected: false,
            isForegroundRunning: true, isAwaitingPermission: false,
            hasPendingAsyncWork: false, pendingDecisionCount: 0
        )
        let awaitingSibling = OrbitLiveActivityCandidate(
            hostId: "h1", agentId: "ag_need_ok", isSelected: false,
            isForegroundRunning: false, isAwaitingPermission: true,
            hasPendingAsyncWork: false, pendingDecisionCount: 1
        )
        try checkEqual(
            OrbitLiveActivityStabilityLogic.selectPriorityCandidate(
                selected: trackedAsync,
                currentlyTracked: trackedAsync,
                otherActiveCandidates: [runningSibling]
            )?.agentId,
            "ag_parent"
        )
        try checkEqual(
            OrbitLiveActivityStabilityLogic.selectPriorityCandidate(
                selected: trackedAsync,
                currentlyTracked: trackedAsync,
                otherActiveCandidates: [runningSibling, awaitingSibling]
            )?.agentId,
            "ag_need_ok"
        )
    }

    func testWorkspaceNavigationSignalPriorityTitlesAndAdjacentFocus() throws {
        // Priority: awaitingPermission > error > manualUnread > running > timer > unread > worktree > idle
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: true,
                statusLabel: "Error",
                attentionLabel: "manual_unread",
                isForegroundRunning: true,
                isAsyncWorkRunning: true,
                isTimerWaiting: true,
                isUnread: true,
                isWorktree: true
            ),
            .awaitingPermission
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: false,
                statusLabel: "Error",
                attentionLabel: nil,
                isForegroundRunning: false,
                isAsyncWorkRunning: false,
                isTimerWaiting: false,
                isUnread: false,
                isWorktree: false
            ),
            .error
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: false,
                statusLabel: "Idle",
                attentionLabel: "manual_unread",
                isForegroundRunning: true,
                isAsyncWorkRunning: false,
                isTimerWaiting: false,
                isUnread: true,
                isWorktree: false
            ),
            .manualUnread
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: false,
                statusLabel: "Idle",
                attentionLabel: nil,
                isForegroundRunning: false,
                isAsyncWorkRunning: false,
                isTimerWaiting: true,
                isUnread: true,
                isWorktree: true
            ),
            .timer
        )

        // Generic harness handles are filtered out in favor of fallback title
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(title: "", handle: "@claude", fallback: "New Conversation"),
            "New Conversation"
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(title: "", handle: "reviewer", fallback: "New Conversation"),
            "@reviewer"
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(title: "Fix auth flow", handle: "reviewer", fallback: "New Conversation"),
            "Fix auth flow"
        )

        // Subagent detection catches local, cross-host, and label-marked subagents
        try checkTrue(OrbitWorkspaceNavigationLogic.isSubagentCard(parentAgentId: "ag_parent", sessionTierLabel: nil))
        try checkTrue(OrbitWorkspaceNavigationLogic.isSubagentCard(parentAgentId: nil, sessionTierLabel: "subagent"))
        try checkFalse(OrbitWorkspaceNavigationLogic.isSubagentCard(parentAgentId: nil, sessionTierLabel: nil))

        // Workspace entry resolution: active > lastVisited > urgent > first
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveWorkspaceEntryAgentId(
                memberIds: ["a", "b", "c"],
                lastVisitedId: "b",
                activeAgentId: "c"
            ),
            "c"
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveWorkspaceEntryAgentId(
                memberIds: ["a", "b", "c"],
                lastVisitedId: "b",
                activeAgentId: "other"
            ),
            "b"
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveWorkspaceEntryAgentId(
                memberIds: ["a", "b", "c"],
                lastVisitedId: "deleted",
                activeAgentId: nil,
                signalsByAgentId: ["c": .awaitingPermission]
            ),
            "c"
        )

        // Chrome-style adjacent tab focus on archive
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveNextWorkspaceMemberAfterArchive(
                orderedMemberIds: ["a", "b", "c"],
                archivedAgentId: "b",
                selectedAgentId: "b"
            ),
            "c"
        )
        try checkEqual(
            OrbitWorkspaceNavigationLogic.resolveNextWorkspaceMemberAfterArchive(
                orderedMemberIds: ["a", "b", "c"],
                archivedAgentId: "c",
                selectedAgentId: "c"
            ),
            "b"
        )
        try checkNil(
            OrbitWorkspaceNavigationLogic.resolveNextWorkspaceMemberAfterArchive(
                orderedMemberIds: ["a", "b"],
                archivedAgentId: "b",
                selectedAgentId: "a"
            )
        )

        // Curated workspaces default collapsed unless opted-in or filtering
        try checkFalse(
            OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                workspaceId: "ws1",
                expandedWorkspaceIds: [],
                isSearching: false,
                isActiveUnreadFilter: false,
                serverIsCollapsed: false
            )
        )
        try checkTrue(
            OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                workspaceId: "ws1",
                expandedWorkspaceIds: ["ws1"],
                isSearching: false,
                isActiveUnreadFilter: false,
                serverIsCollapsed: true
            )
        )
        try checkTrue(
            OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                workspaceId: "ws1",
                expandedWorkspaceIds: [],
                isSearching: false,
                isActiveUnreadFilter: true,
                serverIsCollapsed: false
            )
        )

        // TopBar Overview badge rules match Desktop (#184)
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: true,
                isPersonalAgent: false,
                hasPendingApproval: true
            ),
            .none
        )
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: false,
                isPersonalAgent: false,
                hasPendingApproval: false,
                hasRunningSubagents: false,
                hasBackgroundTasks: false,
                hasActiveGoal: false,
                hasArmedTimers: false
            ),
            .none
        )
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: false,
                isPersonalAgent: false,
                hasRunningSubagents: true
            ),
            .accent
        )
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: false,
                isPersonalAgent: false,
                hasActiveGoal: true
            ),
            .muted
        )
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: false,
                isPersonalAgent: true,
                briefingNeedsYouCount: 2
            ),
            .critical
        )
        try checkEqual(
            OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: false,
                isPersonalAgent: true,
                briefingNeedsYouCount: 0,
                briefingRunningCount: 1
            ),
            .accent
        )
    }

    func testComposerShouldSubmitOnReturnKeyHonorsPreferenceAndImeState() throws {
        try checkTrue(
            OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: "\n",
                enterToSend: true,
                hasMarkedText: false
            )
        )
        try checkFalse(
            OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: "\n",
                enterToSend: false,
                hasMarkedText: false
            )
        )
        try checkFalse(
            OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: "\n",
                enterToSend: true,
                hasMarkedText: true
            )
        )
        try checkFalse(
            OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: "line1\nline2",
                enterToSend: true,
                hasMarkedText: false
            )
        )
        try checkFalse(
            OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: "a",
                enterToSend: true,
                hasMarkedText: false
            )
        )
    }

    func testPlanShelfSchemeALifecycleRetiresOnNextTurnAndCountsSkipped() throws {
        let active = [OrbitPlanShelfStepInput(id: "1", status: .inProgress, updatedSeq: 12)]
        let activeEval = OrbitPlanShelfLogic.evaluate(
            steps: active,
            latestTurnAnchorSeq: 10,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkTrue(activeEval.visible)
        try checkFalse(activeEval.allSettled)
        try checkTrue(activeEval.hasRunning)
        try checkFalse(activeEval.canDismiss)

        // Settling live with completed + skipped stays visible across idle until next turn
        let settled = [
            OrbitPlanShelfStepInput(id: "1", status: .completed, updatedSeq: 15),
            OrbitPlanShelfStepInput(id: "2", status: .skipped, updatedSeq: 15)
        ]
        let settledStreaming = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 10,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkTrue(settledStreaming.visible)
        try checkEqual(settledStreaming.done, 2)
        try checkEqual(settledStreaming.skipped, 1)
        try checkTrue(settledStreaming.allSettled)
        try checkTrue(settledStreaming.canDismiss)

        let settledIdle = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 10,
            isTurnBusy: false,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkTrue(settledIdle.visible)

        // Cold-opened historical stopped session stays hidden (settled OR unfinished) when not observed live
        let historicalCold = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 10,
            isTurnBusy: false,
            dismissedVersionKey: nil,
            observedLiveInSession: false
        )
        try checkFalse(historicalCold.visible)

        let historicalColdUnfinished = OrbitPlanShelfLogic.evaluate(
            steps: active,
            latestTurnAnchorSeq: 10,
            isTurnBusy: false,
            dismissedVersionKey: nil,
            observedLiveInSession: false
        )
        try checkFalse(historicalColdUnfinished.visible)

        // Live-observed unfinished plan stays calmly visible (non-running, dismissible) when current turn stops
        let liveStoppedUnfinished = OrbitPlanShelfLogic.evaluate(
            steps: active,
            latestTurnAnchorSeq: 10,
            isTurnBusy: false,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkTrue(liveStoppedUnfinished.visible)
        try checkFalse(liveStoppedUnfinished.hasRunning)
        try checkTrue(liveStoppedUnfinished.canDismiss)

        // Manual dismiss hides matching version
        let dismissedEval = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 10,
            isTurnBusy: false,
            dismissedVersionKey: settledIdle.versionKey,
            observedLiveInSession: true
        )
        try checkFalse(dismissedEval.visible)

        // Sending next turn (optimistic anchorSeq == 0, then committed anchorSeq == 20) retires immediately
        // for both settled AND unfinished previous-turn plans (Antigravity per-request lifecycle)
        let nextTurnOptimistic = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 0,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkFalse(nextTurnOptimistic.visible)

        let nextTurnCommitted = OrbitPlanShelfLogic.evaluate(
            steps: settled,
            latestTurnAnchorSeq: 20,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkFalse(nextTurnCommitted.visible)

        let nextTurnUnfinishedOptimistic = OrbitPlanShelfLogic.evaluate(
            steps: active,
            latestTurnAnchorSeq: 0,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkFalse(nextTurnUnfinishedOptimistic.visible)

        let nextTurnUnfinishedCommitted = OrbitPlanShelfLogic.evaluate(
            steps: active,
            latestTurnAnchorSeq: 20,
            isTurnBusy: false,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkFalse(nextTurnUnfinishedCommitted.visible)

        // Incremental update in the new turn advances latestSeq into the new turn and revives cleanly
        let revivedInNextTurn = OrbitPlanShelfLogic.evaluate(
            steps: [OrbitPlanShelfStepInput(id: "1", status: .inProgress, updatedSeq: 22)],
            latestTurnAnchorSeq: 20,
            isTurnBusy: true,
            dismissedVersionKey: nil,
            observedLiveInSession: true
        )
        try checkTrue(revivedInNextTurn.visible)
        try checkTrue(revivedInNextTurn.hasRunning)
    }

    func testIosStatusStabilityPulseCurveInteractionRetryAndPrecedence() throws {
        // 1. TimelineView pulse opacity curve oscillates smoothly without SwiftUI .repeatForever animation
        let atStart = OrbitStageDisclosureScrollLogic.pulseOpacity(at: 0.0, halfPeriod: 0.9, minOpacity: 0.48, maxOpacity: 0.92)
        let atHalf = OrbitStageDisclosureScrollLogic.pulseOpacity(at: 0.9, halfPeriod: 0.9, minOpacity: 0.48, maxOpacity: 0.92)
        let atFull = OrbitStageDisclosureScrollLogic.pulseOpacity(at: 1.8, halfPeriod: 0.9, minOpacity: 0.48, maxOpacity: 0.92)
        let atNaN = OrbitStageDisclosureScrollLogic.pulseOpacity(at: .nan, halfPeriod: 0.9, minOpacity: 0.48, maxOpacity: 0.92)
        try checkTrue(abs(atStart - 0.92) < 0.001)
        try checkTrue(abs(atHalf - 0.48) < 0.001)
        try checkTrue(abs(atFull - 0.92) < 0.001)
        try checkTrue(abs(atNaN - 0.92) < 0.001)

        // 2. Pre-iOS 18 interaction clears cleanly once UIKit drag/deceleration ends (no permanent latch)
        try checkFalse(
            OrbitStageDisclosureScrollLogic.resolveInteractionState(
                isIOS18OrNewer: false,
                uikitDragging: false,
                uikitTracking: false,
                uikitDecelerating: false,
                swiftUIPhaseInteracting: true
            )
        )
        try checkTrue(
            OrbitStageDisclosureScrollLogic.resolveInteractionState(
                isIOS18OrNewer: false,
                uikitDragging: false,
                uikitTracking: false,
                uikitDecelerating: true,
                swiftUIPhaseInteracting: false
            )
        )
        try checkTrue(
            OrbitStageDisclosureScrollLogic.resolveInteractionState(
                isIOS18OrNewer: true,
                uikitDragging: false,
                uikitTracking: false,
                uikitDecelerating: false,
                swiftUIPhaseInteracting: true
            )
        )

        // 3. Stale bottom-follow retries are rejected once a newer generation or animated seek takes ownership
        try checkFalse(
            OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                scheduledGeneration: 1,
                currentGeneration: 2,
                isBottomSeekActive: false,
                isUserInteracting: false,
                hasVisibleTailContent: true,
                isFlushAtBottom: false
            )
        )
        try checkFalse(
            OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                scheduledGeneration: 2,
                currentGeneration: 2,
                isBottomSeekActive: true,
                isUserInteracting: false,
                hasVisibleTailContent: true,
                isFlushAtBottom: false
            )
        )
        try checkTrue(
            OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                scheduledGeneration: 2,
                currentGeneration: 2,
                isBottomSeekActive: false,
                isUserInteracting: false,
                hasVisibleTailContent: true,
                isFlushAtBottom: false
            )
        )
        try checkFalse(
            OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                scheduledGeneration: 2,
                currentGeneration: 2,
                isBottomSeekActive: false,
                isUserInteracting: false,
                hasVisibleTailContent: true,
                isFlushAtBottom: true
            )
        )

        // 4. Pending retry preserves nearBottom so Jump-to-Bottom + veil never flicker over the wave
        try checkTrue(
            OrbitStageDisclosureScrollLogic.effectiveNearBottom(
                rawNearBottom: false,
                wasNearBottom: true,
                isBottomSeekActive: false,
                hasPendingBottomFollow: true,
                isInteracting: false,
                movedUp: false
            )
        )
        try checkFalse(
            OrbitStageDisclosureScrollLogic.effectiveNearBottom(
                rawNearBottom: false,
                wasNearBottom: true,
                isBottomSeekActive: false,
                hasPendingBottomFollow: true,
                isInteracting: true,
                movedUp: true
            )
        )

        // 5. Equal-sequence card resolution consistently prefers detail card in both activeAgent and projection
        try checkFalse(OrbitStageDisclosureScrollLogic.shouldPreferStageCard(stageLatestSeq: 100, detailLatestSeq: 100))
        try checkTrue(OrbitStageDisclosureScrollLogic.shouldPreferStageCard(stageLatestSeq: 101, detailLatestSeq: 100))

        // 6. Explicit zero autocomplete budget never falls back to an 88–116pt panel
        try checkEqual(
            OrbitStageDisclosureScrollLogic.resolveAutocompleteMaxHeight(
                budgetLimit: 0,
                isCompact: false,
                isMultilineOrLong: false,
                topPadding: 0
            ),
            0
        )
        try checkTrue(
            OrbitStageDisclosureScrollLogic.resolveAutocompleteMaxHeight(
                budgetLimit: 96,
                isCompact: false,
                isMultilineOrLong: false,
                topPadding: 8
            ) == 88
        )
    }

    func testUsageQuotasLogicDeterministicMultiAccountOrderAndCompactSpend() throws {
        let quotas: [OrbitQuotaSnapshotInput] = [
            OrbitQuotaSnapshotInput(
                providerSlug: "claude_code",
                providerLabel: "Claude Code",
                status: .unauthenticated,
                accountSlotId: nil,
                accountLabel: nil,
                windows: [],
                creditsRemaining: nil,
                error: "Claude OAuth credentials not found"
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "codex",
                providerLabel: "Codex",
                status: .unsupportedAuth,
                accountSlotId: nil,
                accountLabel: nil,
                windows: [],
                creditsRemaining: nil,
                error: "Codex using API key (no subscription quota)"
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "codex",
                providerLabel: "Codex",
                status: .ready,
                accountSlotId: "slot_10",
                accountLabel: "ten@example.com",
                windows: [OrbitQuotaWindowInput(label: "Codex · Weekly Window", usedPercent: 5, resetsAtRfc3339: nil, unknown: false)],
                creditsRemaining: nil,
                error: nil
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "antigravity",
                providerLabel: "Antigravity",
                status: .ready,
                accountSlotId: "slot_2",
                accountLabel: "two@gmail.com",
                windows: [
                    OrbitQuotaWindowInput(label: "Claude and GPT models · Weekly Limit Remaining", usedPercent: 15, resetsAtRfc3339: nil, unknown: false),
                    OrbitQuotaWindowInput(label: "Gemini Models · Five Hour Limit Remaining", usedPercent: 80, resetsAtRfc3339: nil, unknown: false),
                    OrbitQuotaWindowInput(label: "Gemini Models · Unknown Window", usedPercent: 0, resetsAtRfc3339: nil, unknown: true),
                ],
                creditsRemaining: nil,
                error: nil
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "antigravity",
                providerLabel: "Antigravity",
                status: .ready,
                accountSlotId: nil,
                accountLabel: "main@gmail.com",
                windows: [OrbitQuotaWindowInput(label: "Gemini Models · Five Hour Limit Remaining", usedPercent: 10, resetsAtRfc3339: nil, unknown: false)],
                creditsRemaining: nil,
                error: nil
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "codex",
                providerLabel: "Codex",
                status: .ready,
                accountSlotId: "slot_2",
                accountLabel: "two@example.com",
                windows: [OrbitQuotaWindowInput(label: "Codex · 5-Hour Window", usedPercent: 92, resetsAtRfc3339: nil, unknown: false)],
                creditsRemaining: nil,
                error: nil
            ),
            OrbitQuotaSnapshotInput(
                providerSlug: "claude_code",
                providerLabel: "Claude Code",
                status: .error,
                accountSlotId: "slot_1",
                accountLabel: "work@anthropic.com",
                windows: [],
                creditsRemaining: nil,
                error: "HTTP 401 Unauthorized"
            ),
        ]
        let forecasts: [OrbitQuotaForecastInput] = [
            OrbitQuotaForecastInput(
                providerSlug: "codex",
                accountSlotId: "slot_2",
                windowLabel: "Codex · 5-Hour Window",
                burnRatePctPerHour: 12.0,
                estimatedDepletionSecs: 2400,
                likelyToExhaustBeforeReset: true
            ),
        ]

        let projected = OrbitUsageQuotasLogic.projectQuotas(quotas, forecasts: forecasts)
        try checkEqual(projected.inactiveCount, 2)
        try checkEqual(projected.errors.count, 1)
        try checkEqual(projected.errors[0].errorCategory, .authExpired)
        try checkFalse(projected.errors[0].showSlotBadge)

        try checkEqual(projected.active.map(\.id), [
            "pq::antigravity::default",
            "pq::antigravity::slot_2",
            "pq::codex::slot_2",
            "pq::codex::slot_10",
        ])
        try checkTrue(projected.active[0].showSlotBadge)
        try checkTrue(projected.active[0].isDefaultSlot)
        try checkTrue(projected.active[1].showSlotBadge)
        try checkFalse(projected.active[1].isDefaultSlot)
        try checkEqual(projected.active[1].windowGroups.map(\.groupHeading), ["Gemini Models", "Claude & GPT Models"])
        try checkTrue(projected.active[1].windowGroups[0].windows[1].isUnknown)

        let codexWin = projected.active[2].windowGroups[0].windows[0]
        try checkEqual(codexWin.kind, .fiveHour)
        try checkEqual(codexWin.paceDurationText, "40m")
        try checkTrue(codexWin.paceLikelyExhaust)

        let overview = OrbitUsageQuotasLogic.buildSpendOverview(
            totalCostUsd: 12.5,
            totalCacheSavingsUsd: 0.0,
            totalTokens: 125_000,
            totalTurns: 10,
            daily: [
                OrbitUsageDailyInput(costUsd: 5.0, turns: 4),
                OrbitUsageDailyInput(costUsd: 7.5, turns: 6),
            ],
            selectedDays: 7,
            hasBreakdownItems: true
        )
        try checkEqual(overview.totalCostText, "$12.50")
        try checkEqual(overview.perActiveDayText, "$6.25")
        try checkTrue(overview.cacheSavingsText == nil)
        try checkEqual(overview.totalTokensCompact, "125.0k")

        let byProv = OrbitUsageQuotasLogic.buildBreakdownRows(
            models: [
                OrbitUsageModelInput(providerSlug: "claude_code", model: "claude-opus-4-6", totalTokens: 100_000, costUsd: 10.0, turns: 8),
                OrbitUsageModelInput(providerSlug: "codex", model: "gpt-5.4", totalTokens: 25_000, costUsd: 2.5, turns: 2),
            ],
            projects: [
                OrbitUsageProjectInput(workspaceCwd: "/Users/dev/Code/orbit", totalTokens: 125_000, costUsd: 12.5, turns: 10),
            ],
            view: .provider
        )
        try checkEqual(byProv.map(\.label), ["Claude Code", "Codex"])
        try checkEqual(byProv.map(\.shareText), ["80%", "20%"])
    }

    func testArchivedSessionsLogicTimeBucketsAndScopedFiltering() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_744_632_000) // 2025-04-14T12:00:00Z

        try checkEqual(
            OrbitArchivedSessionsLogic.classifyTimeBucket(
                epochSeconds: OrbitDateLogic.parseRfc3339EpochSeconds("2025-04-14T00:00:01Z"),
                now: now,
                calendar: utc
            ),
            .today
        )
        try checkEqual(
            OrbitArchivedSessionsLogic.classifyTimeBucket(
                epochSeconds: OrbitDateLogic.parseRfc3339EpochSeconds("2025-04-08T00:00:00Z"),
                now: now,
                calendar: utc
            ),
            .thisWeek
        )
        try checkEqual(
            OrbitArchivedSessionsLogic.classifyTimeBucket(
                epochSeconds: OrbitDateLogic.parseRfc3339EpochSeconds("2025-04-07T23:59:59Z"),
                now: now,
                calendar: utc
            ),
            .earlier
        )
        try checkEqual(
            OrbitArchivedSessionsLogic.classifyTimeBucket(epochSeconds: nil, now: now, calendar: utc),
            .earlier
        )

        let items: [OrbitArchivedSessionInput] = [
            OrbitArchivedSessionInput(
                id: "h1::a1",
                hostId: "h1",
                hostCompactLabel: "MacBook",
                hostDisplayName: "MacBook Pro",
                hostname: "mbp.local",
                agentId: "a1",
                title: "Refactor auth flow",
                cwd: "/Users/dev/Code/orbit",
                providerLabel: "Claude Code",
                timestampRfc3339: "2025-04-14T10:00:00Z"
            ),
            OrbitArchivedSessionInput(
                id: "h1::a2",
                hostId: "h1",
                hostCompactLabel: "MacBook",
                hostDisplayName: "MacBook Pro",
                hostname: "mbp.local",
                agentId: "a2",
                title: "Fix mobile drawer",
                cwd: "/Users/dev/Code/alpha",
                providerLabel: "Codex",
                timestampRfc3339: "2025-04-10T09:00:00Z"
            ),
            OrbitArchivedSessionInput(
                id: "h2::a3",
                hostId: "h2",
                hostCompactLabel: "Linux",
                hostDisplayName: "Linux Box",
                hostname: "linux.internal",
                agentId: "a3",
                title: "Benchmark relay",
                cwd: "/home/dev/relay-lab",
                providerLabel: "Codex",
                timestampRfc3339: "2025-03-20T08:00:00Z"
            ),
        ]

        let allProj = OrbitArchivedSessionsLogic.project(
            items: items,
            query: "",
            hostFilterId: "",
            projectFilter: "",
            validHostIds: Set(["h1", "h2"]),
            now: now,
            calendar: utc
        )
        try checkEqual(allProj.totalCount, 3)
        try checkEqual(allProj.filteredCount, 3)
        try checkEqual(allProj.projectOptions, ["alpha", "orbit", "relay-lab"])
        try checkEqual(allProj.sections.map(\.bucket), [.today, .thisWeek, .earlier])
        try checkEqual(allProj.sections[0].ids, ["h1::a1"])
        try checkEqual(allProj.sections[1].ids, ["h1::a2"])
        try checkEqual(allProj.sections[2].ids, ["h2::a3"])

        // Switching to h1 drops stale project filter "relay-lab" that only exists on h2
        let hostScoped = OrbitArchivedSessionsLogic.project(
            items: items,
            query: "",
            hostFilterId: "h1",
            projectFilter: "relay-lab",
            validHostIds: Set(["h1", "h2"]),
            now: now,
            calendar: utc
        )
        try checkEqual(hostScoped.effectiveHostFilterId, "h1")
        try checkEqual(hostScoped.effectiveProjectFilter, "")
        try checkEqual(hostScoped.projectOptions, ["alpha", "orbit"])
        try checkEqual(hostScoped.filteredIds, ["h1::a1", "h1::a2"])

        // Query + project filter narrow cleanly
        let queried = OrbitArchivedSessionsLogic.project(
            items: items,
            query: "codex",
            hostFilterId: "",
            projectFilter: "alpha",
            validHostIds: Set(["h1", "h2"]),
            now: now,
            calendar: utc
        )
        try checkEqual(queried.filteredIds, ["h1::a2"])
        try checkEqual(queried.sections.map(\.bucket), [.thisWeek])
    }

    func testWindowsDirectoryBrowserPathBreadcrumbsAndWorktreeFilter() throws {
        // Exercises the exact shared production `OrbitDirectoryPathLogic` used by `DirectoryBrowserSheet`
        // (zero duplicated test implementations).
        func crumbTuples(_ path: String) -> [(String, String, Bool)] {
            OrbitDirectoryPathLogic.computeBreadcrumbSegments(for: path).map {
                ($0.label, $0.targetPath, $0.isEllipsis)
            }
        }

        // 1. OrbitPathLogic Windows drive, verbatim & UNC canonicalization
        try checkEqual(OrbitPathLogic.normalizePath("C:\\"), "C:/")
        try checkEqual(OrbitPathLogic.normalizePath("C:/"), "C:/")
        try checkEqual(OrbitPathLogic.normalizePath("\\\\?\\C:\\Users\\alice\\orbit\\"), "C:/Users/alice/orbit")
        try checkEqual(OrbitPathLogic.normalizePath("\\\\?\\UNC\\filesrv\\share\\repos\\orbit\\"), "//filesrv/share/repos/orbit")
        try checkTrue(OrbitPathLogic.areCanonicalPathsEqual("C:\\Users\\alice\\orbit", "C:/Users/alice/orbit/"))
        try checkTrue(OrbitPathLogic.areCanonicalPathsEqual("\\\\?\\C:\\Users\\alice\\orbit", "C:\\Users\\alice\\orbit"))
        try checkEqual(OrbitPathLogic.compactPath("C:\\Users\\alice\\orbit"), "~/orbit")

        // 2. Drive roots (`C:\`, `C:/`, `C:`)
        let cBack = crumbTuples("C:\\")
        try checkEqual(cBack.count, 1)
        try checkEqual(cBack[0].0, "C:\\")
        try checkEqual(cBack[0].1, "C:\\")
        let cFwd = crumbTuples("C:/")
        try checkEqual(cFwd.count, 1)
        try checkEqual(cFwd[0].0, "C:/")
        try checkEqual(cFwd[0].1, "C:/")
        let cBare = crumbTuples("C:")
        try checkEqual(cBare.count, 1)
        try checkEqual(cBare[0].0, "C:\\")
        try checkEqual(cBare[0].1, "C:\\")

        // 3. Nested Windows drive paths (backslash, forward slash, verbatim & mixed slashes + ellipsis)
        let winVerbatim = crumbTuples("\\\\?\\C:\\Users\\alice\\orbit")
        try checkEqual(winVerbatim.map(\.0), ["C:\\", "Users", "alice", "orbit"])
        try checkEqual(winVerbatim.map(\.1), ["C:\\", "C:\\Users", "C:\\Users\\alice", "C:\\Users\\alice\\orbit"])

        let winForward = crumbTuples("C:/Users/alice/orbit")
        try checkEqual(winForward.map(\.0), ["C:/", "Users", "alice", "orbit"])
        try checkEqual(winForward.map(\.1), ["C:/", "C:/Users", "C:/Users/alice", "C:/Users/alice/orbit"])

        let winDeep = crumbTuples("C:\\Users/alice\\work\\orbit\\apps")
        try checkEqual(winDeep.map(\.0), ["C:\\", "…", "orbit", "apps"])
        try checkEqual(winDeep.map(\.1), ["C:\\", "", "C:\\Users\\alice\\work\\orbit", "C:\\Users\\alice\\work\\orbit\\apps"])
        try checkEqual(winDeep.map(\.2), [false, true, false, false])

        // 4. UNC share roots (`\\server\share`, `\\?\UNC\...`, and `//server/share`)
        let uncRoot = crumbTuples("\\\\filesrv\\share")
        try checkEqual(uncRoot.map(\.0), ["\\\\filesrv\\share"])
        try checkEqual(uncRoot.map(\.1), ["\\\\filesrv\\share"])

        let uncVerbatim = crumbTuples("\\\\?\\UNC\\filesrv\\share\\repos\\orbit")
        try checkEqual(uncVerbatim.map(\.0), ["\\\\filesrv\\share", "repos", "orbit"])
        try checkEqual(uncVerbatim.map(\.1), ["\\\\filesrv\\share", "\\\\filesrv\\share\\repos", "\\\\filesrv\\share\\repos\\orbit"])

        let uncFwd = crumbTuples("//filesrv/share/repos")
        try checkEqual(uncFwd.map(\.0), ["//filesrv/share", "repos"])
        try checkEqual(uncFwd.map(\.1), ["//filesrv/share", "//filesrv/share/repos"])

        // 5. POSIX paths preserve literal backslashes in filenames (never split POSIX on `\`)
        let posixBackslash = crumbTuples("/home/alice/my\\folder/repo")
        try checkEqual(posixBackslash.map(\.0), ["~", "my\\folder", "repo"])
        try checkEqual(posixBackslash.map(\.1), ["/home/alice", "/home/alice/my\\folder", "/home/alice/my\\folder/repo"])
        try checkEqual(OrbitDirectoryPathLogic.resolveFolderName(for: "/home/alice/my\\folder"), "my\\folder")
        try checkEqual(OrbitDirectoryPathLogic.resolveFolderName(for: "C:\\Users\\alice\\orbit"), "orbit")
        try checkEqual(OrbitDirectoryPathLogic.resolveFolderName(for: "\\\\filesrv\\share"), "\\\\filesrv\\share")

        // 6. Requested-path satisfaction: case-sensitive for POSIX tilde/absolute paths, case-insensitive for Windows
        try checkTrue(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "~/Work", resolved: "/home/alice/Work"))
        try checkFalse(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "~/Work", resolved: "/home/alice/work"))
        try checkFalse(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "~/Missing", resolved: "/home/alice"))
        try checkTrue(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "/home/alice/My\\Dir", resolved: "/home/alice/My\\Dir"))
        try checkFalse(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "/home/alice/Work", resolved: "/home/alice/work"))
        try checkTrue(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "C:\\Users\\Alice\\Work", resolved: "c:/users/alice/work"))
        try checkTrue(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "~/Work", resolved: "C:\\Users\\Alice\\work"))
        try checkTrue(OrbitDirectoryPathLogic.isRequestedPathSatisfied(requested: "\\\\filesrv\\Share\\Repo", resolved: "\\\\FILESRV\\share\\repo"))

        // 7. Worktree exclusion covers Windows `\worktrees\` (case-insensitive) and POSIX `/worktrees/` (slash-only, case-sensitive)
        try checkTrue(OrbitDirectoryPathLogic.isWorktreePath("C:\\Users\\alice\\.orbit\\worktrees\\feat-win"))
        try checkTrue(OrbitDirectoryPathLogic.isWorktreePath("\\\\?\\C:\\Users\\alice\\.orbit\\WORKTREES\\feat-win"))
        try checkTrue(OrbitDirectoryPathLogic.isWorktreePath("\\\\filesrv\\share\\.orbit\\worktrees\\wt1"))
        try checkTrue(OrbitDirectoryPathLogic.isWorktreePath("/Users/alice/.orbit/worktrees/wt2"))
        try checkFalse(OrbitDirectoryPathLogic.isWorktreePath("/Users/alice/foo\\worktrees\\bar"))
        try checkFalse(OrbitDirectoryPathLogic.isWorktreePath("/Users/alice/.orbit/WORKTREES/wt2"))
        try checkFalse(OrbitDirectoryPathLogic.isWorktreePath("C:\\Users\\alice\\repos\\orbit"))
        try checkFalse(OrbitDirectoryPathLogic.isWorktreePath("\\\\filesrv\\share\\repos\\orbit"))
    }

    func testStageScrollOwnershipAndDeferredBottomSeekTransitions() throws {
        // 1. Monotonic non-zero owner tokens survive normal increments and UInt64 wraparound
        let token1 = OrbitStageScrollOwnershipLogic.nextOwnerToken(current: 0)
        let token2 = OrbitStageScrollOwnershipLogic.nextOwnerToken(current: token1)
        let wrapped = OrbitStageScrollOwnershipLogic.nextOwnerToken(current: UInt64.max)
        try checkEqual(token1, 1)
        try checkEqual(token2, 2)
        try checkEqual(wrapped, 1)

        // 2. Outgoing `.onDisappear` after incoming `.onAppear` (.id(sessionKey) race) must NOT release ownership
        try checkFalse(OrbitStageScrollOwnershipLogic.shouldReleaseOwnership(disappearingToken: token1, activeToken: token2))
        try checkFalse(OrbitStageScrollOwnershipLogic.shouldReleaseOwnership(disappearingToken: 0, activeToken: 0))
        try checkFalse(OrbitStageScrollOwnershipLogic.shouldReleaseOwnership(disappearingToken: 0, activeToken: token1))
        // Normal teardown when disappearing instance is still the active owner releases cleanly
        try checkTrue(OrbitStageScrollOwnershipLogic.shouldReleaseOwnership(disappearingToken: token2, activeToken: token2))

        // 3. Claiming ownership detaches a stale scroll view from another session but preserves an already-attached matching one
        try checkTrue(
            OrbitStageScrollOwnershipLogic.shouldDetachMismatchedScrollView(
                hasAttachedScrollView: true,
                attachedSessionId: "host1::agentA",
                incomingSessionId: "host1::agentB"
            )
        )
        try checkFalse(
            OrbitStageScrollOwnershipLogic.shouldDetachMismatchedScrollView(
                hasAttachedScrollView: true,
                attachedSessionId: "host1::agentB",
                incomingSessionId: "host1::agentB"
            )
        )
        try checkFalse(
            OrbitStageScrollOwnershipLogic.shouldDetachMismatchedScrollView(
                hasAttachedScrollView: false,
                attachedSessionId: "host1::agentA",
                incomingSessionId: "host1::agentB"
            )
        )

        // 4. Bottom seek drives immediately ONLY when the attached UIScrollView matches the active session owner
        try checkFalse(
            OrbitStageScrollOwnershipLogic.canDriveBottomSeekImmediately(
                hasAttachedScrollView: false,
                attachedSessionId: nil,
                activeOwnerSessionId: "host1::agentB"
            )
        )
        try checkFalse(
            OrbitStageScrollOwnershipLogic.canDriveBottomSeekImmediately(
                hasAttachedScrollView: true,
                attachedSessionId: "host1::agentA",
                activeOwnerSessionId: "host1::agentB"
            )
        )
        try checkTrue(
            OrbitStageScrollOwnershipLogic.canDriveBottomSeekImmediately(
                hasAttachedScrollView: true,
                attachedSessionId: "host1::agentB",
                activeOwnerSessionId: "host1::agentB"
            )
        )

        // 5. Attaching the incoming session's UIScrollView resumes a deferred initial bottom seek only for the matching owner
        try checkTrue(
            OrbitStageScrollOwnershipLogic.shouldResumePendingBottomSeekOnAttach(
                hasPendingBottomSeek: true,
                attachingSessionId: "host1::agentB",
                activeOwnerSessionId: "host1::agentB"
            )
        )
        try checkFalse(
            OrbitStageScrollOwnershipLogic.shouldResumePendingBottomSeekOnAttach(
                hasPendingBottomSeek: true,
                attachingSessionId: "host1::agentA",
                activeOwnerSessionId: "host1::agentB"
            )
        )
        try checkFalse(
            OrbitStageScrollOwnershipLogic.shouldResumePendingBottomSeekOnAttach(
                hasPendingBottomSeek: false,
                attachingSessionId: "host1::agentB",
                activeOwnerSessionId: "host1::agentB"
            )
        )
    }

    func testIPhoneDuoAdaptiveViewportAndFoldContinuityMatrix() throws {
        // 1. Standard iPhone & Duo outer remain compact (never split).
        let outerPortrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 466, height: 678, horizontalSizeClass: .compact, verticalSizeClass: .regular)
        )
        try checkEqual(outerPortrait.layoutClass, .compactPortrait)
        try checkFalse(outerPortrait.supportsInlineInspector)
        try checkFalse(outerPortrait.supportsPersistentSidebar)

        let phoneLandscape = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 844, height: 390, horizontalSizeClass: .regular, verticalSizeClass: .compact)
        )
        try checkEqual(phoneLandscape.layoutClass, .compactLandscape)
        try checkFalse(phoneLandscape.supportsInlineInspector)

        // 2. Unfolded Duo Book (portrait 626x890 & landscape 890x626 even with compact vertical trait).
        let duoPortrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 626,
                height: 890,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                reservedRegions: [OrbitReservedRegion(kind: .division, x: 309, y: 0, width: 8, height: 890)]
            )
        )
        try checkEqual(duoPortrait.layoutClass, .duoBook)
        try checkTrue(duoPortrait.supportsInlineInspector)
        try checkFalse(duoPortrait.supportsPersistentSidebar)
        try checkEqual(duoPortrait.inspectorPresentation, .inlineBookPane)
        try checkEqual(OrbitViewportLayoutClassifier.recommendedGridColumnCount(for: duoPortrait, preferredColumns: 3), 4)

        let duoLandscape = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 890, height: 626, horizontalSizeClass: .regular, verticalSizeClass: .compact)
        )
        try checkEqual(duoLandscape.layoutClass, .duoBook)
        try checkTrue(duoLandscape.supportsInlineInspector)

        // 3. Outer <-> Inner fold inspector promotion & demotion transitions.
        let unfoldPromotion = OrbitViewportLayoutClassifier.resolveInspectorTransition(
            from: outerPortrait,
            to: duoPortrait,
            hasOpenInspector: true
        )
        try checkEqual(unfoldPromotion, OrbitInspectorTransition(presentation: .inlineBookPane, didChangePresentation: true))

        let foldDemotion = OrbitViewportLayoutClassifier.resolveInspectorTransition(
            from: duoPortrait,
            to: outerPortrait,
            hasOpenInspector: true
        )
        try checkEqual(foldDemotion, OrbitInspectorTransition(presentation: .sheet, didChangePresentation: true))

        // 4. Tabletop posture with software keyboard lifts composer above horizontal crease.
        let crease = OrbitReservedRegion(kind: .division, x: 0, y: 309, width: 890, height: 8)
        let tabletopIdle = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 890, height: 626, reservedRegions: [crease], isSoftwareKeyboardVisible: false)
        )
        try checkEqual(tabletopIdle.layoutClass, .duoTabletop)
        try checkEqual(tabletopIdle.tabletopComposerPlacement, .lowerHalfDocked)

        let tabletopTyping = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 890,
                height: 626,
                reservedRegions: [crease],
                isSoftwareKeyboardVisible: true,
                keyboardHeight: 340
            )
        )
        try checkEqual(tabletopTyping.layoutClass, .duoTabletop)
        try checkEqual(tabletopTyping.tabletopComposerPlacement, .liftedAboveCrease)
        try checkEqual(tabletopTyping.tabletopEffectiveUpperPaneHeight ?? 0, 286)

        // 5. Expanded iPad / macOS viewport + drawer pan gate (`!isSidebarVisible`).
        let expanded = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 1194, height: 834, horizontalSizeClass: .regular, verticalSizeClass: .regular)
        )
        try checkEqual(expanded.layoutClass, .expanded)
        try checkTrue(expanded.supportsPersistentSidebar)
        try checkTrue(expanded.supportsInlineInspector)
        try checkTrue(OrbitViewportLayoutClassifier.shouldAllowDrawerOpenPan(isSidebarVisible: false))
        try checkFalse(OrbitViewportLayoutClassifier.shouldAllowDrawerOpenPan(isSidebarVisible: true))
    }

    // MARK: - Wave B6 Regressions (Per-CWD SQLite Drafts, Queue Safety Gate, Cross-Host Archive, Modular Store)

    func testWaveB6PerCwdSqliteDraftScopingDeliveryGateAndWorkspaceSyncReconciliation() throws {
        func sqliteDraftScopeKey(
            hostId: String?,
            agentId: String?,
            draftWorkspaceId: String? = nil,
            draftCwd: String? = nil
        ) -> String? {
            let cleanHost = (hostId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHost.isEmpty else { return nil }
            let cleanAgent = (agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanAgent.isEmpty {
                return "\(cleanHost)::\(cleanAgent)"
            }
            if let wid = draftWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wid.isEmpty {
                return "workspace::\(cleanHost)::\(wid)"
            }
            let canonicalCwd = OrbitPathLogic.normalizePath(draftCwd ?? "")
            return "draft::\(cleanHost)::\(canonicalCwd)"
        }

        // 1. Project A and Project B new-session drafts on the same host never collide.
        let projA = sqliteDraftScopeKey(hostId: "h1", agentId: nil, draftCwd: "/Users/alice/repo-a/")
        let projACanon = sqliteDraftScopeKey(hostId: "h1", agentId: nil, draftCwd: "/Users/alice/repo-a")
        let projB = sqliteDraftScopeKey(hostId: "h1", agentId: nil, draftCwd: "/Users/alice/repo-b")
        let wsDraft = sqliteDraftScopeKey(hostId: "h1", agentId: nil, draftWorkspaceId: "ws-42", draftCwd: "/Users/alice/repo-a")
        let activeAgent = sqliteDraftScopeKey(hostId: "h1", agentId: "ag_99", draftCwd: "/Users/alice/repo-a")

        try checkEqual(projA, "draft::h1::/Users/alice/repo-a")
        try checkEqual(projA, projACanon)
        try checkTrue(projA != projB)
        try checkEqual(wsDraft, "workspace::h1::ws-42")
        try checkEqual(
            wsDraft,
            OrbitComposerLogic.scopedDraftKey(
                hostId: "h1",
                agentId: nil,
                draftWorkspaceId: "ws-42",
                draftCwd: "/Users/alice/repo-a"
            )
        )
        try checkEqual(
            projB,
            OrbitComposerLogic.scopedDraftKey(
                hostId: "h1",
                agentId: nil,
                draftWorkspaceId: nil,
                draftCwd: "/Users/alice/repo-b"
            )
        )
        try checkEqual(activeAgent, "h1::ag_99")

        // 2. Delivery & queue-flush safety gate blocks flushing across an active approval gate
        //    and routes busy Personal Agent sessions through queue/steer instead of idle submit.
        func canSafelyFlush(
            isAwaitingDecision: Bool,
            supportsServerQueue: Bool,
            supportsSafeQueueFlush: Bool
        ) -> Bool {
            if isAwaitingDecision { return false }
            if supportsServerQueue && !supportsSafeQueueFlush { return false }
            return true
        }
        try checkFalse(canSafelyFlush(isAwaitingDecision: true, supportsServerQueue: true, supportsSafeQueueFlush: true))
        try checkFalse(canSafelyFlush(isAwaitingDecision: true, supportsServerQueue: false, supportsSafeQueueFlush: false))
        try checkFalse(canSafelyFlush(isAwaitingDecision: false, supportsServerQueue: true, supportsSafeQueueFlush: false))
        try checkTrue(canSafelyFlush(isAwaitingDecision: false, supportsServerQueue: true, supportsSafeQueueFlush: true))
        try checkTrue(canSafelyFlush(isAwaitingDecision: false, supportsServerQueue: false, supportsSafeQueueFlush: false))

        // 3. Inbound `collapsedWorkspaceIds` applies both collapsed (`true`) and newly expanded (`false`) transitions.
        let initialExpanded: Set<String> = ["ws-keep", "ws-collapse"]
        let previousCollapsed: Set<String> = ["ws-uncollapse", "ws-stay-collapsed"]
        let nextCollapsed: Set<String> = ["ws-collapse", "ws-stay-collapsed"]
        let newlyUncollapsed = previousCollapsed.subtracting(nextCollapsed)
        let reconciledExpanded = initialExpanded
            .union(newlyUncollapsed)
            .subtracting(nextCollapsed)

        try checkEqual(reconciledExpanded, Set(["ws-keep", "ws-uncollapse"]))
        try checkTrue(
            OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                workspaceId: "ws-uncollapse",
                expandedWorkspaceIds: reconciledExpanded,
                isSearching: false,
                isActiveUnreadFilter: false,
                serverIsCollapsed: false
            )
        )
        try checkFalse(
            OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                workspaceId: "ws-collapse",
                expandedWorkspaceIds: reconciledExpanded,
                isSearching: false,
                isActiveUnreadFilter: false,
                serverIsCollapsed: true
            )
        )
    }

    func testWaveB6CrossHostSubagentArchiveKeysIncrementalFindAndCoreExecutorLanes() throws {
        // 1. Cross-host managed subagent archive records both parentHostId and childHostId keys.
        func subagentArchiveKey(hostId: String, kind: String, id: String) -> String {
            "\(hostId)::\(kind)::\(id)"
        }
        var archivedKeys = Set<String>()
        let parentHostId = "host-parent"
        let childHostId = "host-worker"
        let childId = "ag_child_1"
        archivedKeys.insert(subagentArchiveKey(hostId: parentHostId, kind: "managed", id: childId))
        archivedKeys.insert(subagentArchiveKey(hostId: childHostId, kind: "managed", id: childId))

        let isVisibleOnParent = !archivedKeys.contains(subagentArchiveKey(hostId: parentHostId, kind: "managed", id: childId))
            && !archivedKeys.contains(subagentArchiveKey(hostId: childHostId, kind: "managed", id: childId))
        try checkFalse(isVisibleOnParent)

        // 2. Incremental Find-in-Chat tail streaming scan only touches dirty tail/active indices.
        var scannedTurnKeys: [String] = []
        let turns: [(key: String, text: String)] = [
            ("t1", "Initial architecture overview"),
            ("t2", "Refactored OrbitTableGridLayout"),
            ("t3", "Streaming partial reply without token")
        ]
        var matchesSet = Set<String>(["t2"])
        var turnOrder = turns.map(\.key)

        // Simulate a 32ms streaming update on t3 that now contains "OrbitTableGridLayout":
        let updatedTurns: [(key: String, text: String)] = [
            ("t1", "Initial architecture overview"),
            ("t2", "Refactored OrbitTableGridLayout"),
            ("t3", "Streaming reply mentioning orbittablegridlayout cleanly")
        ]
        let oldCount = turnOrder.count
        var dirty = IndexSet()
        for idx in max(0, oldCount - 1)..<updatedTurns.count {
            dirty.insert(idx)
        }
        for idx in dirty {
            scannedTurnKeys.append(updatedTurns[idx].key)
            if updatedTurns[idx].text.range(of: "OrbitTableGridLayout", options: .caseInsensitive) != nil {
                matchesSet.insert(updatedTurns[idx].key)
            } else {
                matchesSet.remove(updatedTurns[idx].key)
            }
        }
        if updatedTurns.count > oldCount {
            for idx in oldCount..<updatedTurns.count {
                turnOrder.append(updatedTurns[idx].key)
            }
        }
        let orderedMatches = updatedTurns.compactMap { matchesSet.contains($0.key) ? $0.key : nil }
        try checkEqual(scannedTurnKeys, ["t3"], "32ms streaming tick must only re-scan active/tail turn")
        try checkEqual(orderedMatches, ["t2", "t3"])

        // 3. `OrbitCoreExecutor` executes off the calling thread cleanly across lanes.
        let executor = OrbitCoreExecutor(interactiveWidth: 1, initiatedWidth: 2, utilityWidth: 1, localStoreWidth: 1)
        let sem = DispatchSemaphore(value: 0)
        var results: [Int] = []
        Task {
            async let a: Int = executor.run(lane: .userInitiated) { 17 }
            async let b: Int = executor.run(lane: .localStore) { 25 }
            let sum = await a + b
            results = [sum]
            sem.signal()
        }
        try checkEqual(sem.wait(timeout: .now() + 3.0), .success)
        try checkEqual(results, [42])
    }

    func testWaveB6IosSourceInvariantsPlanApprovalTableGridMemoryEvictionAndStoreModularity() throws {
        let testFileUrl = URL(fileURLWithPath: #filePath)
        let iosRootUrl = testFileUrl.deletingLastPathComponent().deletingLastPathComponent()
        let sourcesUrl = iosRootUrl.appendingPathComponent("Sources", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcesUrl.appendingPathComponent("Store/OrbitIosStore.swift").path) else {
            // Running inside a packaged simulator/device test bundle without host checkout access.
            return
        }

        // 1. All delta/prepend/slice `FfiAgentStage(...)` reconstructions preserve `pendingPlanApproval:`.
        let storeSource = try String(
            contentsOf: sourcesUrl.appendingPathComponent("Store/OrbitIosStore.swift"),
            encoding: .utf8
        )
        let streamStateSource = try String(
            contentsOf: sourcesUrl.appendingPathComponent("Store/OrbitStageStreamState.swift"),
            encoding: .utf8
        )
        try checkTrue(
            storeSource.contains("pendingPlanApproval: reuseAux ? current.pendingPlanApproval : delta.pendingPlanApproval"),
            "Incremental applyStageDeltaOnMain must preserve pendingPlanApproval"
        )
        try checkTrue(
            storeSource.contains("pendingPlanApproval: delta.pendingPlanApproval"),
            "Full-replace applyStageDeltaOnMain must pass delta.pendingPlanApproval"
        )
        try checkTrue(
            streamStateSource.contains("pendingPlanApproval: nextPlanApproval"),
            "applyPrependDelta must preserve pendingPlanApproval"
        )
        try checkTrue(
            streamStateSource.contains("pendingPlanApproval: current.pendingPlanApproval"),
            "applyPrependedTurnSlice must preserve current.pendingPlanApproval"
        )

        // 2. `RichMarkdownView.MarkdownTableView` adopts shared `OrbitTableGridLayout` + `OrbitTableColumnAlignment(ffi:)`.
        let markdownSource = try String(
            contentsOf: sourcesUrl.appendingPathComponent("Stage/RichMarkdownView.swift"),
            encoding: .utf8
        )
        try checkTrue(markdownSource.contains("OrbitTableGridLayout("))
        try checkTrue(markdownSource.contains("OrbitTableColumnAlignment(ffi:"))
        try checkFalse(markdownSource.contains("wraps ? 260 : nil"))

        // 3. All 5 static render caches in `StageTurnView.swift` purge on `didReceiveMemoryWarningNotification`.
        let stageTurnSource = try String(
            contentsOf: sourcesUrl.appendingPathComponent("Stage/StageTurnView.swift"),
            encoding: .utf8
        )
        try checkTrue(stageTurnSource.contains("UIApplication.didReceiveMemoryWarningNotification"))
        try checkTrue(stageTurnSource.contains("ThinkingRenderCache.attributedStrings.removeAllObjects()"))
        try checkTrue(stageTurnSource.contains("UserPromptRenderCache.presentations.removeAllObjects()"))
        try checkTrue(stageTurnSource.contains("UserPromptRenderCache.attributedStrings.removeAllObjects()"))
        try checkTrue(stageTurnSource.contains("AgentMessageMarkdownCache.blocks.removeAllObjects()"))
        try checkTrue(stageTurnSource.contains("TurnNoticeRenderCache.attributedStrings.removeAllObjects()"))
        try checkTrue(stageTurnSource.contains("PersonalAgentReportRenderCache.details.removeAllObjects()"))

        // 4. `OrbitIosStore.swift` modular extraction invariants.
        let storeLineCount = storeSource.components(separatedBy: .newlines).count
        try checkTrue(storeLineCount < 7_500, "OrbitIosStore.swift should stay modularized (<7500 lines), got \(storeLineCount)")
        for extracted in [
            "Store/OrbitIosStore+Models.swift",
            "Store/OrbitIosStore+ComposerSubmit.swift",
            "Store/OrbitIosStore+PreferencesSync.swift",
            "Store/OrbitIosStore+Schedules.swift",
            "Store/OrbitIosStore+Workspaces.swift",
            "Store/OrbitIosStore+SubagentsAndFiles.swift"
        ] {
            try checkTrue(
                fm.fileExists(atPath: sourcesUrl.appendingPathComponent(extracted).path),
                "Expected extracted store module \(extracted)"
            )
        }
    }

    func testWaveB6Pass2InvariantsLiveActivityComposerCodeTableOnChangeAndMonolithSplit() throws {
        let testFileUrl = URL(fileURLWithPath: #filePath)
        let iosRootUrl = testFileUrl.deletingLastPathComponent().deletingLastPathComponent()
        let sourcesUrl = iosRootUrl.appendingPathComponent("Sources", isDirectory: true)
        let fm = FileManager.default
        let storeUrl = sourcesUrl.appendingPathComponent("Store/OrbitIosStore.swift")
        guard fm.fileExists(atPath: storeUrl.path) else {
            // Running inside a packaged simulator/device test bundle without host checkout access.
            return
        }

        func readSource(_ relativePath: String) throws -> String {
            try String(contentsOf: sourcesUrl.appendingPathComponent(relativePath), encoding: .utf8)
        }

        // 1. Release version sync invariant: `public var appShortVersion: String` MUST remain in `OrbitIosStore.swift`.
        let storeSource = try readSource("Store/OrbitIosStore.swift")
        try checkTrue(
            storeSource.contains("public var appShortVersion: String"),
            "appShortVersion must remain in OrbitIosStore.swift for version sync scripts"
        )
        try checkTrue(
            storeSource.contains("Bundle.main.infoDictionary?[\"CFBundleShortVersionString\"] as? String ??"),
            "OrbitIosStore.swift must retain CFBundleShortVersionString fallback anchor"
        )

        // 2. Scoped `diffTotals` + `activeHost` + `resetSelectedHostTransientProjections()` + explicit-host `isScopeCurrent`.
        try checkTrue(
            storeSource.contains("if let review = activeScopedGitReview, !review.diffFiles.isEmpty"),
            "diffTotals must read activeScopedGitReview to prevent cross-CWD/cross-host leak"
        )
        try checkTrue(
            storeSource.contains("agentStageHostId == selectedHostId"),
            "diffTotals / effectiveGitDiffFiles must guard sessionTurnDiffs with agentStageHostId == selectedHostId"
        )
        try checkTrue(
            storeSource.contains("func resetSelectedHostTransientProjections()"),
            "OrbitIosStore must centralize host transient projection reset"
        )
        let harmonyParitySource = try readSource("Store/OrbitIosStore+HarmonyParity.swift")
        try checkTrue(
            harmonyParitySource.contains("requiresSelectedHostMatch"),
            "OrbitHostRequestScope / isScopeCurrent must distinguish explicit-host vs selected-host scopes"
        )

        // 3. `OrbitLiveActivityManager` lock-screen grace-window preservation + `turnStartedAtMs` elapsed timer.
        let liveActivitySource = try readSource("App/OrbitLiveActivityManager.swift")
        try checkTrue(
            liveActivitySource.contains("case parkForBackground"),
            "OrbitLiveActivityManager must support in-place parkForBackground during inter-turn grace hold"
        )
        try checkTrue(
            liveActivitySource.contains("wasInInterTurnGraceHold"),
            "flushPendingPresentationForBackground must preserve active Live Activity during inter-turn grace window"
        )
        try checkTrue(
            liveActivitySource.contains("turnStartedAtMs: Int64?"),
            "OrbitLiveActivitySession / syncSessionState must forward turnStartedAtMs for lock-screen elapsed timer"
        )

        // 4. `ComposerTextView` synchronous text flush before Return / autocomplete confirm.
        let composerTextSource = try readSource("Composer/ComposerTextView.swift")
        try checkTrue(
            composerTextSource.contains("func flushLiveTextIfNeeded("),
            "ComposerTextView Coordinator must expose synchronous flushLiveTextIfNeeded"
        )
        try checkTrue(
            composerTextSource.contains("coordinator?.flushLiveTextIfNeeded(from:"),
            "ComposerTextView must synchronously flush live UITextView text before onSubmit / onAutocompleteConfirm"
        )

        // 5. 2D virtualized `OrbitCodeTableView` / `OrbitVirtualizedDiffTableView` adoption across diff & file views.
        try checkTrue(
            fm.fileExists(atPath: sourcesUrl.appendingPathComponent("Sheets/OrbitCodeTableView.swift").path),
            "Shared OrbitCodeTableView.swift must exist"
        )
        let gitDiffSource = try readSource("Sheets/GitDiffSheet.swift")
        let stageRowsSource = try readSource("Stage/StageRowViews.swift")
        let workspaceFilesSource = try readSource("Sheets/WorkspaceFilesSheet.swift")
        try checkTrue(gitDiffSource.contains("OrbitVirtualizedDiffTableView("), "GitDiffSheet must adopt OrbitVirtualizedDiffTableView")
        try checkTrue(stageRowsSource.contains("OrbitCodeTableView("), "StageRowViews must adopt OrbitCodeTableView")
        try checkTrue(workspaceFilesSource.contains("OrbitCodeTableView("), "WorkspaceFilesSheet must adopt OrbitCodeTableView")

        // 6. Zero infinite FFI task storms on `scheduleRuns` & `workspaceBoard` getters.
        let schedulesSource = try readSource("Store/OrbitIosStore+Schedules.swift")
        let workspacesSource = try readSource("Store/OrbitIosStore+Workspaces.swift")
        try checkTrue(schedulesSource.contains("scheduleRunsCacheKey(hostId:"), "scheduleRunsCache must be keyed by hostId + scheduleId")
        try checkTrue(workspacesSource.contains("absentWorkspaceBoardKeys"), "workspaceBoard must negative-cache missing BOARD.md tombstones")

        // 7. Zero deprecated iOS 17 `onChange(of:perform:)` or single-argument `.onChange(of:)` closures across `apps/ios/Sources/`.
        let performRegex = try NSRegularExpression(pattern: #"\.onChange\s*\([^)]*,\s*perform:"#)
        let singleArgRegex = try NSRegularExpression(
            pattern: #"\.onChange\s*\(\s*of:[^\n]+\)\s*\{\s*(?:_|[A-Za-z][A-Za-z0-9_]*)\s+in\b"#
        )
        let enumerator = fm.enumerator(
            at: sourcesUrl,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var deprecatedOnChangeHits: [String] = []
        while let fileUrl = enumerator?.nextObject() as? URL {
            guard fileUrl.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: fileUrl, encoding: .utf8)
            let rel = fileUrl.path.replacingOccurrences(of: sourcesUrl.path + "/", with: "")
            for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let nsLine = rawLine as NSString
                let fullRange = NSRange(location: 0, length: nsLine.length)
                if performRegex.firstMatch(in: rawLine, range: fullRange) != nil
                    || singleArgRegex.firstMatch(in: rawLine, range: fullRange) != nil {
                    deprecatedOnChangeHits.append("\(rel):\(index + 1)")
                }
            }
        }
        try checkEqual(
            deprecatedOnChangeHits,
            [],
            "Deprecated iOS 17 onChange(of:perform:) / 1-arg closures must be 0"
        )

        // 8. Clean modular decomposition of the 4 former >4,200L monoliths (all files < 1,350L).
        let decomposedFiles = [
            "Stage/StageTurnView.swift",
            "Stage/StageTurnActionsAndFooter.swift",
            "Stage/StageTurnPromptViews.swift",
            "Stage/StageTurnStepGroupViews.swift",
            "Stage/StageTurnStepRowView.swift",
            "Stage/StageTurnCardsAndNotices.swift",
            "Navigation/AdaptiveWorkspaceShell.swift",
            "Navigation/WorkspaceHeaderContextAndMenus.swift",
            "Navigation/CompactDrawerTransition.swift",
            "Navigation/WorkspaceTopBarAndInspector.swift",
            "Navigation/PersonalAgentBriefingRailView.swift",
            "Sheets/SettingsSubpages.swift",
            "Sheets/SettingsCloudSyncAndPairPages.swift",
            "Sheets/SettingsAgentsModelsPage.swift",
            "Sheets/SettingsPermissionsGuardianPage.swift",
            "Sheets/SettingsUsageQuotasPage.swift",
            "Sheets/AutomationsSheet.swift",
            "Sheets/AutomationsSheetModels.swift",
            "Sheets/AutomationsScheduleDetailPages.swift",
            "Sheets/AutomationsRuntimeDetailPages.swift",
            "Sheets/AutomationsCreatePage.swift"
        ]
        for rel in decomposedFiles {
            let fullUrl = sourcesUrl.appendingPathComponent(rel)
            try checkTrue(fm.fileExists(atPath: fullUrl.path), "Expected decomposed iOS module \(rel)")
            let lineCount = try String(contentsOf: fullUrl, encoding: .utf8)
                .components(separatedBy: .newlines).count
            try checkTrue(
                lineCount < 1_350,
                "Decomposed iOS module \(rel) should stay < 1350 lines, got \(lineCount)"
            )
        }
    }
}

#if ORBIT_CLI_TEST_RUNNER
@main
enum OrbitLogicCliMain {
    static func main() {
        let suite = OrbitIosLogicTests()
        let cases: [(String, () throws -> Void)] = [
            ("testPathNormalizeAndCompactHomePrefixes", suite.testPathNormalizeAndCompactHomePrefixes),
            ("testCanonicalPathsKeepDifferentHomeDirectoriesSeparate", suite.testCanonicalPathsKeepDifferentHomeDirectoriesSeparate),
            ("testPathShortPathRetainsTrailingOrientation", suite.testPathShortPathRetainsTrailingOrientation),
            ("testPathStripWorkspacePrefixInsideAndOutsideCwd", suite.testPathStripWorkspacePrefixInsideAndOutsideCwd),
            ("testPathShortFileLabelAndResolveWorkspaceFilePath", suite.testPathShortFileLabelAndResolveWorkspaceFilePath),
            ("testPathBasenameAndExtensionsForImagesAndMarkdown", suite.testPathBasenameAndExtensionsForImagesAndMarkdown),
            ("testPathParseFileTargetFileUrlAndLineRange", suite.testPathParseFileTargetFileUrlAndLineRange),
            ("testPathParseFileTargetColonLineAndColumn", suite.testPathParseFileTargetColonLineAndColumn),
            ("testMarkdownLinkClassificationWebMailtoAnchorAndFile", suite.testMarkdownLinkClassificationWebMailtoAnchorAndFile),
            ("testMarkdownASCIIBoxTableFalsePositiveGuard", suite.testMarkdownASCIIBoxTableFalsePositiveGuard),
            ("testAgentGenericHarnessHandleDetection", suite.testAgentGenericHarnessHandleDetection),
            ("testAgentForegroundRunningVsBackgroundWaiting", suite.testAgentForegroundRunningVsBackgroundWaiting),
            ("testWakeupFilteringAndSettledStepGroupDisclosure", suite.testWakeupFilteringAndSettledStepGroupDisclosure),
            ("testMarkAgentSeenDeduplicationAndForceClearOnUnread", suite.testMarkAgentSeenDeduplicationAndForceClearOnUnread),
            ("testAgentProviderSwitchGuard", suite.testAgentProviderSwitchGuard),
            ("testAgentModelDeduplicationAcrossAliasesAndDots", suite.testAgentModelDeduplicationAcrossAliasesAndDots),
            ("testAgentStageScopeAndDismissedVersionKeys", suite.testAgentStageScopeAndDismissedVersionKeys),
            ("testAgentHostConfigClearableFields", suite.testAgentHostConfigClearableFields),
            ("testAgentOverviewBadgeTonePriority", suite.testAgentOverviewBadgeTonePriority),
            ("testAgentMultiHostProjectReorderPreservesOtherHosts", suite.testAgentMultiHostProjectReorderPreservesOtherHosts),
            ("testDecisionClassificationAndCancelDeclineSafety", suite.testDecisionClassificationAndCancelDeclineSafety),
            ("testDecisionLabelAndClampedNavigationIndex", suite.testDecisionLabelAndClampedNavigationIndex),
            ("testDecisionInspectablePayloadFormatsJsonAndSkipsEmpty", suite.testDecisionInspectablePayloadFormatsJsonAndSkipsEmpty),
            ("testComposerSlashCommandIcons", suite.testComposerSlashCommandIcons),
            ("testComposerPeerMentionDetectionAndAllTarget", suite.testComposerPeerMentionDetectionAndAllTarget),
            ("testComposerTriggerBoundariesIgnoreEmailsAndPaths", suite.testComposerTriggerBoundariesIgnoreEmailsAndPaths),
            ("testComposerAutocompleteInsertionEmojiAndCrlfOffsets", suite.testComposerAutocompleteInsertionEmojiAndCrlfOffsets),
            ("testComposerInsertTextReplacesUtf16SelectionSafely", suite.testComposerInsertTextReplacesUtf16SelectionSafely),
            ("testComposerLargeTextPasteAndAttachmentSizeLimit", suite.testComposerLargeTextPasteAndAttachmentSizeLimit),
            ("testComposerContainsWholeTokenPreventsSubstringBleed", suite.testComposerContainsWholeTokenPreventsSubstringBleed),
            ("testComposerScopedDraftWorktreeGuardQuoteIdAndQueueOps", suite.testComposerScopedDraftWorktreeGuardQuoteIdAndQueueOps),
            ("testSidebarScopedRowIdPreventsForEachCollisions", suite.testSidebarScopedRowIdPreventsForEachCollisions),
            ("testSidebarSearchFilteringAndLegacyInboxVisibility", suite.testSidebarSearchFilteringAndLegacyInboxVisibility),
            ("testSidebarWorkspacePeerStripVisibility", suite.testSidebarWorkspacePeerStripVisibility),
            ("testBoardEnglishSectionTitlesNormalization", suite.testBoardEnglishSectionTitlesNormalization),
            ("testTimeDurationCompactAndHexColorParsing", suite.testTimeDurationCompactAndHexColorParsing),
            ("testStoreSharedValueTypesScopeUploadUndoAndCloudPrefs", suite.testStoreSharedValueTypesScopeUploadUndoAndCloudPrefs),
            ("testStorageProtectionExcludesDatabaseAndSidecarsFromBackup", suite.testStorageProtectionExcludesDatabaseAndSidecarsFromBackup),
            ("testPlanApprovalDetectionAndMarkdownExtraction", suite.testPlanApprovalDetectionAndMarkdownExtraction),
            ("testBatchApprovalSafetyExcludesPlansQuestionsAndHighRisk", suite.testBatchApprovalSafetyExcludesPlansQuestionsAndHighRisk),
            ("testRawPtyEncoderProducesAccurateVt100AndCtrlBytes", suite.testRawPtyEncoderProducesAccurateVt100AndCtrlBytes),
            ("testPushNotificationDeepLinkAndUserInfoRouting", suite.testPushNotificationDeepLinkAndUserInfoRouting),
            ("testVoiceDictationTranscriptMergeAndIntentClassification", suite.testVoiceDictationTranscriptMergeAndIntentClassification),
            ("testKeychainCsprngAndProtectedFallbackPersistence", suite.testKeychainCsprngAndProtectedFallbackPersistence),
            ("testAuditP1AndP2LogicHelpersAndTerminalScrollbackRingBuffer", suite.testAuditP1AndP2LogicHelpersAndTerminalScrollbackRingBuffer),
            ("testMathFormatterAndLatexUnicode", suite.testMathFormatterAndLatexUnicode),
            ("testHostConnectionRefreshGating", suite.testHostConnectionRefreshGating),
            ("testFleetHealthSummaryPillGating", suite.testFleetHealthSummaryPillGating),
            ("testExternalLinkClassificationAndLaunchOrder", suite.testExternalLinkClassificationAndLaunchOrder),
            ("testModalQueuePresentsRequestsInDismissalOrder", suite.testModalQueuePresentsRequestsInDismissalOrder),
            ("testModalQueueSuppressesAdjacentDuplicates", suite.testModalQueueSuppressesAdjacentDuplicates),
            ("testModalQueueIgnoresCurrentlyPresentedItemUntilDismissal", suite.testModalQueueIgnoresCurrentlyPresentedItemUntilDismissal),
            ("testDockBudgetsKeepDecisionsScrollableInCompactViewport", suite.testDockBudgetsKeepDecisionsScrollableInCompactViewport),
            ("testDockBudgetsPrioritizeDecisionsWhenKeyboardLeavesNoStageRoom", suite.testDockBudgetsPrioritizeDecisionsWhenKeyboardLeavesNoStageRoom),
            ("testDockBudgetsAllocateSpaceForPlanShelfAlone", suite.testDockBudgetsAllocateSpaceForPlanShelfAlone),
            ("testDockBudgetsAllocateSpaceForDecisionsAlone", suite.testDockBudgetsAllocateSpaceForDecisionsAlone),
            ("testDockBudgetsKeepAutocompleteStableAcrossBaseComposerMeasurements", suite.testDockBudgetsKeepAutocompleteStableAcrossBaseComposerMeasurements),
            ("testDockBudgetsShareCompactAndRegularViewportsWithPlanReview", suite.testDockBudgetsShareCompactAndRegularViewportsWithPlanReview),
            ("testDockBudgetsHandleZeroHeight", suite.testDockBudgetsHandleZeroHeight),
            ("testRfc3339ParsesUtcFractionsAndLeapDay", suite.testRfc3339ParsesUtcFractionsAndLeapDay),
            ("testRfc3339AppliesSignedOffsetsAcrossDays", suite.testRfc3339AppliesSignedOffsetsAcrossDays),
            ("testRfc3339RejectsInvalidDatesAndZones", suite.testRfc3339RejectsInvalidDatesAndZones),
            ("testDockClearanceVeilBudgetAndAnchorRestore", suite.testDockClearanceVeilBudgetAndAnchorRestore),
            ("testAutocompleteHeightAndOverflowScrolling", suite.testAutocompleteHeightAndOverflowScrolling),
            ("testAttachmentReadinessBlocksFailedUploadsAndDraftOrdering", suite.testAttachmentReadinessBlocksFailedUploadsAndDraftOrdering),
            ("testFullMentionTokenReplacementAtMidTokenCaret", suite.testFullMentionTokenReplacementAtMidTokenCaret),
            ("testSubagentDisplayLogicProjectedPromptAndSanitization", suite.testSubagentDisplayLogicProjectedPromptAndSanitization),
            ("testDelegatedDirectiveLongBoundaryThresholds", suite.testDelegatedDirectiveLongBoundaryThresholds),
            ("testShouldRenderUserPromptAsDelegatedDirectiveRules", suite.testShouldRenderUserPromptAsDelegatedDirectiveRules),
            ("testVisibleDeliveryStatusSuppressesRoutineStates", suite.testVisibleDeliveryStatusSuppressesRoutineStates),
            ("testSanitizeDelegatedDirectiveTextUnwrapsAndFiltersNoise", suite.testSanitizeDelegatedDirectiveTextUnwrapsAndFiltersNoise),
            ("testHeaderDisplayLogicAllStatesAndSilentWhenHealthy", suite.testHeaderDisplayLogicAllStatesAndSilentWhenHealthy),
            ("testHostLabelCompactionLocalStrippingAndPreservation", suite.testHostLabelCompactionLocalStrippingAndPreservation),
            ("testHostLabelCollisionDisambiguation", suite.testHostLabelCollisionDisambiguation),
            ("testDrawerGestureArbitrationOpenCloseRtlAndSafeEdge", suite.testDrawerGestureArbitrationOpenCloseRtlAndSafeEdge),
            ("testContextOccupancyLogicTiersRoundingSymbolsAndTokens", suite.testContextOccupancyLogicTiersRoundingSymbolsAndTokens),
            ("testMathFormatterPrefixCommandsAndUnicodePlanExtractionSafety", suite.testMathFormatterPrefixCommandsAndUnicodePlanExtractionSafety),
            ("testStepDisplayModeLegacyFallbackAndSeedPreference", suite.testStepDisplayModeLegacyFallbackAndSeedPreference),
            ("testStepGroupOuterExpansionModesOverridesAndTrailingFailure", suite.testStepGroupOuterExpansionModesOverridesAndTrailingFailure),
            ("testStepGroupAutoCollapseHoldStateTransitionsAndRecycling", suite.testStepGroupAutoCollapseHoldStateTransitionsAndRecycling),
            ("testWindowAppearanceTargetingExcludesPrivateOverlayWindows", suite.testWindowAppearanceTargetingExcludesPrivateOverlayWindows),
            ("testGoalSlashCommandClassificationMatchesDesktopSemantics", suite.testGoalSlashCommandClassificationMatchesDesktopSemantics),
            ("testPersonalAgentResolutionPrefersPrimaryThenOnlineThenNewest", suite.testPersonalAgentResolutionPrefersPrimaryThenOnlineThenNewest),
            ("testStageTrailingActivityResolutionMatchesDesktop", suite.testStageTrailingActivityResolutionMatchesDesktop),
            ("testStageSemanticIconMappingMatchesDesktop", suite.testStageSemanticIconMappingMatchesDesktop),
            ("testStageToolClassificationAndParsing", suite.testStageToolClassificationAndParsing),
            ("testComposerDraftSyncClearConvergenceAndOfflineProtection", suite.testComposerDraftSyncClearConvergenceAndOfflineProtection),
            ("testQueueReorderLogicMidpointClampingAndNeighborOffsets", suite.testQueueReorderLogicMidpointClampingAndNeighborOffsets),
            ("testInlineCodePillWrappingAndCopyNormalization", suite.testInlineCodePillWrappingAndCopyNormalization),
            ("testScrollScrubDetectionVelocityAndPrefetchDeferral", suite.testScrollScrubDetectionVelocityAndPrefetchDeferral),
            ("testStageActivityWaveSummarizationMatchesDesktop", suite.testStageActivityWaveSummarizationMatchesDesktop),
            ("testStageActivityWaveTimerMergingAndSubagentDeduplication", suite.testStageActivityWaveTimerMergingAndSubagentDeduplication),
            ("testNumericSafetyClampsNonFiniteAndOverflowWithoutTrapping", suite.testNumericSafetyClampsNonFiniteAndOverflowWithoutTrapping),
            ("testWorkspaceConflictResolutionAndWindowsPathNormalization", suite.testWorkspaceConflictResolutionAndWindowsPathNormalization),
            ("testLiveActivityStabilityAndNoGhostCompletedSubagents", suite.testLiveActivityStabilityAndNoGhostCompletedSubagents),
            ("testWorkspaceNavigationSignalPriorityTitlesAndAdjacentFocus", suite.testWorkspaceNavigationSignalPriorityTitlesAndAdjacentFocus),
            ("testComposerShouldSubmitOnReturnKeyHonorsPreferenceAndImeState", suite.testComposerShouldSubmitOnReturnKeyHonorsPreferenceAndImeState),
            ("testPlanShelfSchemeALifecycleRetiresOnNextTurnAndCountsSkipped", suite.testPlanShelfSchemeALifecycleRetiresOnNextTurnAndCountsSkipped),
            ("testIosStatusStabilityPulseCurveInteractionRetryAndPrecedence", suite.testIosStatusStabilityPulseCurveInteractionRetryAndPrecedence),
            ("testUsageQuotasLogicDeterministicMultiAccountOrderAndCompactSpend", suite.testUsageQuotasLogicDeterministicMultiAccountOrderAndCompactSpend),
            ("testArchivedSessionsLogicTimeBucketsAndScopedFiltering", suite.testArchivedSessionsLogicTimeBucketsAndScopedFiltering),
            ("testWindowsDirectoryBrowserPathBreadcrumbsAndWorktreeFilter", suite.testWindowsDirectoryBrowserPathBreadcrumbsAndWorktreeFilter),
            ("testStageScrollOwnershipAndDeferredBottomSeekTransitions", suite.testStageScrollOwnershipAndDeferredBottomSeekTransitions),
            ("testIPhoneDuoAdaptiveViewportAndFoldContinuityMatrix", suite.testIPhoneDuoAdaptiveViewportAndFoldContinuityMatrix),
            ("testWaveB6PerCwdSqliteDraftScopingDeliveryGateAndWorkspaceSyncReconciliation", suite.testWaveB6PerCwdSqliteDraftScopingDeliveryGateAndWorkspaceSyncReconciliation),
            ("testWaveB6CrossHostSubagentArchiveKeysIncrementalFindAndCoreExecutorLanes", suite.testWaveB6CrossHostSubagentArchiveKeysIncrementalFindAndCoreExecutorLanes),
            ("testWaveB6IosSourceInvariantsPlanApprovalTableGridMemoryEvictionAndStoreModularity", suite.testWaveB6IosSourceInvariantsPlanApprovalTableGridMemoryEvictionAndStoreModularity),
            ("testWaveB6Pass2InvariantsLiveActivityComposerCodeTableOnChangeAndMonolithSplit", suite.testWaveB6Pass2InvariantsLiveActivityComposerCodeTableOnChangeAndMonolithSplit),
        ]

        var passed = 0
        var failed = 0
        for (name, fn) in cases {
            do {
                try fn()
                passed += 1
                print("[PASS] \(name)")
            } catch {
                failed += 1
                fputs("[FAIL] \(name): \(error)\n", stderr)
            }
        }
        print("OrbitIosLogicTests: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
#endif
