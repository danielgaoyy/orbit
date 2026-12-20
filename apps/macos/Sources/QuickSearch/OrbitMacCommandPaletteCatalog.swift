import AppKit
import Foundation
import SwiftUI

extension OrbitMacCommandPaletteContentView {
    // MARK: - Catalog Construction & Relevance Ranking

    func shortcut(_ action: OrbitShortcutActionId) -> String {
        store.shortcuts.effectiveChord(for: action).macDisplayString
    }

    func buildCommandRows() -> [OrbitMacPaletteRow] {
        let hasActiveScope = store.activeScope != nil
        let targetHostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        let isRemoteTargetHost = if let targetHostId { !store.isHostLocal(targetHostId) } else { false }

        var rows: [OrbitMacPaletteRow] = [
            OrbitMacPaletteRow(
                id: "cmd.new_conversation",
                section: .commands,
                title: OrbitL10n.tr("New Conversation"),
                subtitle: OrbitL10n.tr("Start a fresh agent conversation"),
                keywords: "new session thread draft create",
                icon: "square.and.pencil",
                provider: nil,
                shortcutHint: shortcut(.newConversation),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.newSession)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_sidebar",
                section: .commands,
                title: OrbitL10n.tr("Toggle Sidebar"),
                subtitle: OrbitL10n.tr("Show or hide the fleet navigation sidebar"),
                keywords: "sidebar left panel navigation",
                icon: "sidebar.left",
                provider: nil,
                shortcutHint: shortcut(.toggleSidebar),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.toggleSidebar)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_inspector",
                section: .commands,
                title: OrbitL10n.tr("Toggle Inspector"),
                subtitle: OrbitL10n.tr("Show or hide the right workbench side panel"),
                keywords: "inspector side panel right workbench",
                icon: "sidebar.right",
                provider: nil,
                shortcutHint: shortcut(.toggleSidePanel),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.toggleInspector)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_overview",
                section: .commands,
                title: OrbitL10n.tr("Toggle Overview"),
                subtitle: OrbitL10n.tr("Show or hide the live session Overview rail"),
                keywords: "overview hud subagents goals touched files",
                icon: "list.bullet.rectangle",
                provider: nil,
                shortcutHint: shortcut(.toggleOverviewHud),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .toggleOverview
            ),
            OrbitMacPaletteRow(
                id: "cmd.workspace_directory",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Directory"),
                subtitle: OrbitL10n.tr("Switch workspace peers or spawn a collaborator"),
                keywords: "directory peers workspace switcher collaborators",
                icon: "rectangle.stack",
                provider: nil,
                shortcutHint: shortcut(.openWorkspaceDirectory),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openWorkspaceDirectory
            ),
            OrbitMacPaletteRow(
                id: "cmd.next_attention",
                section: .commands,
                title: OrbitL10n.tr("Jump to Next Attention"),
                subtitle: OrbitL10n.tr("Focus the next conversation awaiting approval"),
                keywords: "approval attention permission triage next",
                icon: "exclamationmark.circle",
                provider: nil,
                shortcutHint: shortcut(.nextAttention),
                badgeText: store.fleet.totalPendingApprovals > 0 ? "\(store.fleet.totalPendingApprovals)" : nil,
                badgeTone: .warning,
                isAttention: store.fleet.totalPendingApprovals > 0,
                markedSnippet: nil,
                execution: .nextAttention
            ),
            OrbitMacPaletteRow(
                id: "cmd.quick_open_file",
                section: .commands,
                title: OrbitL10n.tr("Quick Open File"),
                subtitle: OrbitL10n.tr("Fuzzy-find any workspace file with path:line"),
                keywords: "file open quick jump line",
                icon: "doc.text.magnifyingglass",
                provider: nil,
                shortcutHint: shortcut(.quickOpenFile),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .quickOpenFile
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_review",
                section: .commands,
                title: OrbitL10n.tr("Open Review / Git Diff"),
                subtitle: OrbitL10n.tr("Inspect staged and unstaged changes in the Inspector"),
                keywords: "git diff review changes commit stage",
                icon: "arrow.left.arrow.right.square",
                provider: nil,
                shortcutHint: shortcut(.toggleDiff),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.review, OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_files",
                section: .commands,
                title: OrbitL10n.tr("Open Files Explorer"),
                subtitle: OrbitL10n.tr("Browse workspace files in the right Inspector"),
                keywords: "files tree explorer directory workspace",
                icon: "folder",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.files, OrbitL10n.tr("Files"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_terminal",
                section: .commands,
                title: OrbitL10n.tr("Open Terminal"),
                subtitle: OrbitL10n.tr("Open interactive PTY terminal for this workspace"),
                keywords: "terminal shell pty ghostty console",
                icon: "terminal",
                provider: nil,
                shortcutHint: shortcut(.toggleTerminal),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.terminal, OrbitL10n.tr("Terminal"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_board",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Board"),
                subtitle: OrbitL10n.tr("View and edit shared BOARD.md mission status"),
                keywords: "board.md mission workspace collaboration notes",
                icon: "list.clipboard",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.board, OrbitL10n.tr("Board"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_scripts",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Scripts"),
                subtitle: OrbitL10n.tr("Manage orbit.json dev servers and tasks"),
                keywords: "scripts orbit.json services dev server run",
                icon: "play.rectangle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.scripts, OrbitL10n.tr("Scripts"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_artifacts",
                section: .commands,
                title: OrbitL10n.tr("Open Artifacts"),
                subtitle: OrbitL10n.tr("Inspect generated documents, reports, and previews"),
                keywords: "artifacts preview reports html outputs",
                icon: "cube",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.artifacts, OrbitL10n.tr("Artifacts"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_browser",
                section: .commands,
                title: OrbitL10n.tr("Open Browser Preview"),
                subtitle: OrbitL10n.tr("Preview local web servers inside the Inspector"),
                keywords: "browser web preview localhost url",
                icon: "globe",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.browser, OrbitL10n.tr("Browser"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_side_question",
                section: .commands,
                title: OrbitL10n.tr("Ask Side Question (/btw)"),
                subtitle: OrbitL10n.tr("Ask a quick side question without interrupting the active agent"),
                keywords: "btw side question qa ask context",
                icon: "bubble.left.and.exclamationmark.bubble.right",
                provider: nil,
                shortcutHint: shortcut(.toggleSideQuestion),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.sideQuestion, OrbitL10n.tr("Side Q&A"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.worktree_handoff",
                section: .commands,
                title: OrbitL10n.tr("Worktree Handoff…"),
                subtitle: OrbitL10n.tr("Apply or move changes between git worktree and local checkout"),
                keywords: "worktree handoff apply move git branch patch",
                icon: "arrow.triangle.merge",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openWorktreeHandoff
            ),
            OrbitMacPaletteRow(
                id: "cmd.export_transcript",
                section: .commands,
                title: OrbitL10n.tr("Export Transcript…"),
                subtitle: OrbitL10n.tr("Export active conversation as Markdown, HTML, or JSON"),
                keywords: "export transcript markdown html json save share",
                icon: "square.and.arrow.up",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openExportTranscript
            ),
            OrbitMacPaletteRow(
                id: "cmd.copy_code_blocks",
                section: .commands,
                title: OrbitL10n.tr("Copy Code Blocks…"),
                subtitle: OrbitL10n.tr("Pick and copy fenced code snippets from this conversation"),
                keywords: "copy code blocks snippet clipboard fenced",
                icon: "doc.on.clipboard",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openCopyCodeBlocks
            ),
            OrbitMacPaletteRow(
                id: "cmd.pairing_qr",
                section: .commands,
                title: OrbitL10n.tr("Pairing QR Code…"),
                subtitle: OrbitL10n.tr("Pair Orbit iOS or Android with end-to-end encryption"),
                keywords: "qr pair mobile phone ios android e2ee",
                icon: "qrcode",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openPairingQr
            ),
            OrbitMacPaletteRow(
                id: "cmd.archived_conversations",
                section: .commands,
                title: OrbitL10n.tr("Archived Conversations…"),
                subtitle: OrbitL10n.tr("Search, restore, or permanently delete archived sessions"),
                keywords: "archived restore unarchive history trash",
                icon: "archivebox",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openArchivedSheet
            ),
            OrbitMacPaletteRow(
                id: "cmd.restart_local_daemon",
                section: .commands,
                title: OrbitL10n.tr("Restart Local Daemon"),
                subtitle: OrbitL10n.tr("Hot-restart local orbit daemon without killing running shims"),
                keywords: "daemon restart sync local sidecar socket",
                icon: "bolt.horizontal.circle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .restartLocalDaemon
            ),
            OrbitMacPaletteRow(
                id: "cmd.refresh_fleet",
                section: .commands,
                title: OrbitL10n.tr("Refresh Fleet"),
                subtitle: OrbitL10n.tr("Reload hosts, sidebar, and active timeline"),
                keywords: "refresh reload sync fleet",
                icon: "arrow.clockwise",
                provider: nil,
                shortcutHint: "⌘R",
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.refreshFleet)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings",
                section: .commands,
                title: OrbitL10n.tr("Settings"),
                subtitle: OrbitL10n.tr("Open native Orbit preferences"),
                keywords: "settings preferences config",
                icon: "gearshape",
                provider: nil,
                shortcutHint: shortcut(.openSettings),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.openSettings)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.hosts",
                section: .commands,
                title: OrbitL10n.tr("Settings: Hosts & Pairing"),
                subtitle: OrbitL10n.tr("Manage local and remote SSH / relay hosts"),
                keywords: "settings hosts ssh pair remote fleet",
                icon: OrbitMacSettingsSection.hosts.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.hosts)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.shortcuts",
                section: .commands,
                title: OrbitL10n.tr("Settings: Keyboard Shortcuts"),
                subtitle: OrbitL10n.tr("Customize keybindings and global Quick Dispatch hotkey"),
                keywords: "settings shortcuts keybindings hotkey",
                icon: OrbitMacSettingsSection.shortcuts.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.shortcuts)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.cloud_sync",
                section: .commands,
                title: OrbitL10n.tr("Settings: Cloud Sync"),
                subtitle: OrbitL10n.tr("Configure zero-knowledge encrypted fleet vault sync"),
                keywords: "settings cloud sync vault passphrase",
                icon: OrbitMacSettingsSection.cloudSync.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.cloudSync)
            ),
            OrbitMacPaletteRow(
                id: "cmd.automations",
                section: .commands,
                title: OrbitL10n.tr("Automations"),
                subtitle: OrbitL10n.tr("View autonomous goals, cron schedules, and monitors"),
                keywords: "automations goals schedules cron workflows",
                icon: OrbitMacSettingsSection.automations.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openAutomations
            ),
            OrbitMacPaletteRow(
                id: "cmd.personal_agent",
                section: .commands,
                title: OrbitL10n.tr("Personal Agent"),
                subtitle: OrbitL10n.tr("Open Personal Agent router and fleet briefing"),
                keywords: "personal agent router briefing overview",
                icon: "sparkles",
                provider: nil,
                shortcutHint: shortcut(.openGlobalOverview),
                badgeText: store.personalAgentNeedsYouCount > 0 ? "\(store.personalAgentNeedsYouCount)" : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .openPersonalAgent
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.light",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: Light"),
                subtitle: OrbitL10n.tr("Alabaster Paper monochrome light surface"),
                keywords: "theme appearance light mode alabaster",
                icon: "sun.max",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .light ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.light)
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.dark",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: Dark"),
                subtitle: OrbitL10n.tr("Obsidian Graphite native macOS dark surface"),
                keywords: "theme appearance dark mode obsidian",
                icon: "moon",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .dark ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.dark)
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.system",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: System"),
                subtitle: OrbitL10n.tr("Follow macOS system appearance automatically"),
                keywords: "theme appearance system auto",
                icon: "circle.lefthalf.filled",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .system ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.system)
            ),
            OrbitMacPaletteRow(
                id: "cmd.cycle_permission_mode",
                section: .commands,
                title: OrbitL10n.tr("Cycle Permission Mode"),
                subtitle: OrbitL10n.fmt("Current: %@", OrbitMacComposerLogic.permissionModeLabel(store.effectiveComposerMode)),
                keywords: "permission mode ask auto accept edits full access",
                icon: OrbitMacComposerLogic.permissionModeSymbol(store.effectiveComposerMode),
                provider: nil,
                shortcutHint: shortcut(.cycleMode),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .cyclePermissionMode
            ),
            OrbitMacPaletteRow(
                id: "cmd.add_project_folder",
                section: .commands,
                title: OrbitL10n.tr("Add Project Folder…"),
                subtitle: isRemoteTargetHost
                    ? OrbitL10n.tr("Browse remote directories and pin a project folder to the fleet sidebar")
                    : OrbitL10n.tr("Pin a local repository folder to the fleet sidebar"),
                keywords: "add project folder open directory repo",
                icon: "folder.badge.plus",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .addProjectFolder
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_enter_to_send",
                section: .commands,
                title: OrbitL10n.tr("Toggle Enter to Send"),
                subtitle: preferences.sendOnEnter
                    ? OrbitL10n.tr("Currently: Enter sends · Shift+Enter newline")
                    : OrbitL10n.tr("Currently: ⌘Enter sends · Enter newline"),
                keywords: "enter send newline composer keyboard",
                icon: "return",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .toggleEnterToSend
            ),
            OrbitMacPaletteRow(
                id: "cmd.reopen_closed_tab",
                section: .commands,
                title: OrbitL10n.tr("Reopen Closed Inspector Tab"),
                subtitle: OrbitL10n.tr("Restore the most recently closed right-panel tab"),
                keywords: "reopen closed tab undo inspector",
                icon: "arrow.uturn.backward.square",
                provider: nil,
                shortcutHint: shortcut(.reopenClosedSideTab),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .reopenClosedInspectorTab
            ),
            OrbitMacPaletteRow(
                id: "cmd.prev_workspace_session",
                section: .commands,
                title: OrbitL10n.tr("Previous Workspace Session"),
                subtitle: OrbitL10n.tr("Switch to the previous peer thread in this workspace"),
                keywords: "previous peer workspace session tab",
                icon: "chevron.left.circle",
                provider: nil,
                shortcutHint: shortcut(.prevWorkspaceSession),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .stepWorkspaceSession(-1)
            ),
            OrbitMacPaletteRow(
                id: "cmd.next_workspace_session",
                section: .commands,
                title: OrbitL10n.tr("Next Workspace Session"),
                subtitle: OrbitL10n.tr("Switch to the next peer thread in this workspace"),
                keywords: "next peer workspace session tab",
                icon: "chevron.right.circle",
                provider: nil,
                shortcutHint: shortcut(.nextWorkspaceSession),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .stepWorkspaceSession(1)
            ),
            OrbitMacPaletteRow(
                id: "cmd.onboarding",
                section: .commands,
                title: OrbitL10n.tr("Setup Guide"),
                subtitle: OrbitL10n.tr("Open the Orbit macOS welcome and CLI readiness guide"),
                keywords: "onboarding setup welcome guide cli readiness",
                icon: "sparkles.rectangle.stack",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openOnboarding
            ),
            OrbitMacPaletteRow(
                id: "cmd.check_updates",
                section: .commands,
                title: OrbitL10n.tr("Check for Updates…"),
                subtitle: OrbitL10n.tr("Check Sparkle 2 appcast for newer Orbit builds"),
                keywords: "update upgrade sparkle version check",
                icon: "arrow.down.circle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .checkForUpdates
            ),
        ]

        if hasActiveScope {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.fork_conversation",
                    section: .commands,
                    title: OrbitL10n.tr("Fork Conversation"),
                    subtitle: OrbitL10n.tr("Branch a copy of this conversation in the same directory"),
                    keywords: "fork branch duplicate conversation",
                    icon: "tuningfork",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .forkConversation(worktree: false)
                )
            )
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.fork_worktree",
                    section: .commands,
                    title: OrbitL10n.tr("Fork Conversation in Worktree"),
                    subtitle: OrbitL10n.tr("Branch this session inside an isolated git worktree"),
                    keywords: "fork worktree isolated git branch",
                    icon: "arrow.triangle.branch",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .forkConversation(worktree: true)
                )
            )
        }

        if store.effectiveComposerSupportsFastMode {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.toggle_fast_mode",
                    section: .commands,
                    title: OrbitL10n.tr("Toggle Fast Mode"),
                    subtitle: store.effectiveComposerFastMode
                        ? OrbitL10n.tr("Fast mode is currently enabled")
                        : OrbitL10n.tr("Enable faster low-latency generation"),
                    keywords: "fast mode speed turbo",
                    icon: "hare",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: store.effectiveComposerFastMode ? OrbitL10n.tr("On") : nil,
                    badgeTone: .success,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .toggleFastMode
                )
            )
        }

        if let host = store.fleet.activeHost {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.reconnect_host",
                    section: .commands,
                    title: OrbitL10n.fmt("Reconnect %@", host.displayName),
                    subtitle: OrbitL10n.tr("Re-establish direct or relay connection to active host"),
                    keywords: "reconnect host daemon offline network",
                    icon: "antenna.radiowaves.left.and.right",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .reconnectActiveHost
                )
            )
        }

        if let undo = store.ui.lastArchivedUndo {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.undo_archive",
                    section: .commands,
                    title: OrbitL10n.fmt("Undo Archive: %@", undo.title),
                    subtitle: OrbitL10n.tr("Restore the most recently archived conversation"),
                    keywords: "undo archive restore",
                    icon: "arrow.uturn.backward",
                    provider: nil,
                    shortcutHint: "⌘Z",
                    badgeText: nil,
                    badgeTone: .info,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .undoLastArchive
                )
            )
        }

        // Dynamic Workspace Scripts (`orbit.json`)
        for script in store.activeWorkspaceScripts {
            let isRunning = script.status == .running
            let verb = isRunning ? OrbitL10n.tr("Stop Script") : OrbitL10n.tr("Run Script")
            rows.append(
                OrbitMacPaletteRow(
                    id: "script:\(script.workspaceId):\(script.name)",
                    section: .commands,
                    title: "\(verb): \(script.name)",
                    subtitle: script.command,
                    keywords: "script service run stop orbit.json \(script.name) \(script.command)",
                    icon: isRunning ? "stop.circle.fill" : "play.circle",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: isRunning ? OrbitL10n.tr("Running") : nil,
                    badgeTone: isRunning ? .success : .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .toggleWorkspaceScript(name: script.name, isRunning: isRunning)
                )
            )
        }

        // Dynamic External Editors
        let shortCwd = OrbitPathLogic.shortPath(store.activeCwd)
        let activeHostIsLocal = store.isActiveHostLocal
        for editor in externalEditors {
            if !activeHostIsLocal && editor.ffiKind == nil && editor.editorId != "ghostty" && editor.editorId != "iterm2" && editor.editorId != "warp" {
                continue
            }
            if !activeHostIsLocal && editor.editorId == "finder" {
                continue
            }
            rows.append(
                OrbitMacPaletteRow(
                    id: editor.id,
                    section: .commands,
                    title: OrbitL10n.fmt("Open in %@", editor.label),
                    subtitle: shortCwd,
                    keywords: "open external editor ide \(editor.label) \(shortCwd)",
                    icon: editor.systemSymbolName,
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .openExternalEditor(
                        editorId: editor.editorId,
                        ffiKind: editor.ffiKind,
                        label: editor.label,
                        symbol: editor.systemSymbolName
                    )
                )
            )
        }

        return rows
    }
}
