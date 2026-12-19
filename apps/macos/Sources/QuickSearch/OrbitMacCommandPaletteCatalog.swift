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
                execution: .openInspectorTab(.review, OrbitL10n.tr("Review"))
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

    func buildSessionAndHostRows() -> (
        attention: [OrbitMacPaletteRow],
        conversations: [OrbitMacPaletteRow],
        hosts: [OrbitMacPaletteRow],
        archived: [OrbitMacPaletteRow]
    ) {
        let hosts = store.fleet.hosts
        var hostNameById: [String: String] = Dictionary(minimumCapacity: hosts.count)
        var hostRows: [OrbitMacPaletteRow] = []
        for host in hosts {
            hostNameById[host.hostId] = host.displayName
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            let stateText: String = {
                switch host.connectionState {
                case .onlineDirect: return OrbitL10n.tr("Direct")
                case .onlineRelay: return OrbitL10n.tr("Relay")
                case .connectingDirect, .connectingRelay: return OrbitL10n.tr("Connecting")
                case .disconnected: return OrbitL10n.tr("Offline")
                }
            }()
            hostRows.append(
                OrbitMacPaletteRow(
                    id: "host:\(host.hostId)",
                    section: .hosts,
                    title: host.displayName,
                    subtitle: "\(host.hostname) · \(host.agentCount) \(OrbitL10n.tr("sessions"))",
                    keywords: "\(host.hostname) \(host.sshAlias ?? "") host",
                    icon: "desktopcomputer",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: stateText,
                    badgeTone: isOnline ? (host.connectionState == .onlineRelay ? .info : .success) : .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .delegateAction(.selectHost(hostId: host.hostId))
                )
            )
        }

        var attentionRows: [OrbitMacPaletteRow] = []
        var conversationRows: [OrbitMacPaletteRow] = []
        var seenSessions: Set<String> = []

        func appendConversation(_ conv: FfiSidebarConversation, isNeedsAttention: Bool) {
            let agent = conv.agent
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(agent) else { return }
            let dedupKey = "\(conv.hostId)::\(agent.agentId)"
            guard seenSessions.insert(dedupKey).inserted else { return }

            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: agent.title,
                handle: agent.handle,
                fallback: agent.agentId
            )
            let hostName = hostNameById[conv.hostId] ?? conv.hostId
            let path = OrbitPathLogic.shortPath(agent.cwd)
            let branchSuffix = (agent.worktreeBranch?.isEmpty == false) ? " · \(agent.worktreeBranch ?? "")" : ""
            let subtitle = "\(hostName) · \(path)\(branchSuffix)"
            let badge: String? = {
                if isNeedsAttention || agent.isAwaitingPermission {
                    return agent.attentionLabel ?? OrbitL10n.tr("Approval")
                }
                if agent.isForegroundRunning || agent.isRunning {
                    return OrbitL10n.tr("Running")
                }
                return OrbitMacPaletteHelpers.relativeTimestamp(from: agent.updatedAtRfc3339)
            }()
            let tone: OrbitMacPaletteRow.BadgeTone = {
                if isNeedsAttention || agent.isAwaitingPermission { return .warning }
                if agent.isForegroundRunning || agent.isRunning { return .success }
                return .neutral
            }()
            let targetSection: OrbitMacPaletteSectionKind = (isNeedsAttention || agent.isAwaitingPermission)
                ? .needsApproval
                : .conversations
            let row = OrbitMacPaletteRow(
                id: "session:\(dedupKey)",
                section: targetSection,
                title: title,
                subtitle: subtitle,
                keywords: "\(hostName) \(agent.cwd) \(agent.handle ?? "") \(agent.providerLabel) \(agent.worktreeBranch ?? "")",
                icon: "bubble.left.and.text.bubble.right",
                provider: agent.provider,
                shortcutHint: nil,
                badgeText: badge,
                badgeTone: tone,
                isAttention: targetSection == .needsApproval,
                markedSnippet: nil,
                execution: .delegateAction(.selectSession(hostId: conv.hostId, agentId: agent.agentId))
            )
            if targetSection == .needsApproval {
                attentionRows.append(row)
            } else {
                conversationRows.append(row)
            }
        }

        if let sidebar = store.fleet.sidebar {
            for conv in sidebar.needsAttention {
                appendConversation(conv, isNeedsAttention: true)
            }
            for conv in sidebar.pinnedConversations {
                appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
            }
            for project in sidebar.projects {
                for conv in project.conversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
                for ws in project.workspaces {
                    for conv in ws.conversations {
                        appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                    }
                }
                for conv in project.unclassifiedConversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
            }
        }

        // Archived sessions across all hosts
        var archivedRows: [OrbitMacPaletteRow] = []
        var seenArchived: Set<String> = []
        for (hostId, detail) in store.fleet.hostDetailsById {
            let hostName = hostNameById[hostId] ?? detail.host.displayName
            for agent in detail.archivedAgents {
                guard OrbitMacSidebarPresentation.isVisibleArchivedCard(agent) else { continue }
                let key = "\(hostId)::\(agent.agentId)"
                guard seenArchived.insert(key).inserted else { continue }
                let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                    title: agent.title,
                    handle: agent.handle,
                    fallback: agent.agentId
                )
                archivedRows.append(
                    OrbitMacPaletteRow(
                        id: "archived:\(key)",
                        section: .archived,
                        title: title,
                        subtitle: "\(hostName) · \(OrbitPathLogic.shortPath(agent.cwd))",
                        keywords: "archived \(hostName) \(agent.cwd) \(agent.providerLabel)",
                        icon: "archivebox",
                        provider: agent.provider,
                        shortcutHint: nil,
                        badgeText: OrbitL10n.tr("Restore"),
                        badgeTone: .neutral,
                        isAttention: false,
                        markedSnippet: nil,
                        execution: .unarchiveAndOpen(hostId: hostId, agentId: agent.agentId)
                    )
                )
            }
        }

        return (attentionRows, conversationRows, hostRows, archivedRows)
    }

    func buildWorkspaceFileRows(queryBody: String, limit: Int) -> [OrbitMacPaletteRow] {
        let files = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store)
        guard !files.isEmpty else { return [] }
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(queryBody)
        let gitStatus = OrbitMacPaletteHelpers.gitStatusMap(from: store.activeGitReview)
        let quickRecents = OrbitMacPaletteHelpers.loadQuickOpenRecents()

        func makeFileRow(
            path: String,
            base: String,
            titleIndices: [Int]?,
            subtitleIndices: [Int]?,
            score: Int
        ) -> OrbitMacPaletteRow {
            let dirHint: String = {
                let dir = (path as NSString).deletingLastPathComponent
                return (dir.isEmpty || dir == ".") ? OrbitPathLogic.shortPath(store.activeCwd) : dir
            }()
            let gitBadge = gitStatus[path]
            let lineBadge = parsed.line.map { "L\($0)" }
            let combinedBadge: String? = {
                if let lineBadge, let gitBadge { return "\(lineBadge) · \(gitBadge)" }
                return lineBadge ?? gitBadge
            }()
            let badgeTone: OrbitMacPaletteRow.BadgeTone = {
                if let gitBadge {
                    switch gitBadge.uppercased() {
                    case "A", "?", "??": return .success
                    case "D": return .danger
                    case "M", "R": return .warning
                    default: break
                    }
                }
                return parsed.line != nil ? .info : .neutral
            }()
            return OrbitMacPaletteRow(
                id: "file:\(path)",
                section: .workspaceFiles,
                title: base,
                subtitle: dirHint,
                keywords: path,
                icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                provider: nil,
                shortcutHint: nil,
                badgeText: combinedBadge,
                badgeTone: badgeTone,
                isAttention: false,
                markedSnippet: nil,
                execution: .openWorkspaceFile(path: path, line: parsed.line),
                titleMatchIndices: titleIndices,
                subtitleMatchIndices: subtitleIndices,
                score: score
            )
        }

        if parsed.query.isEmpty {
            // O(N) top-K pick without sorting 10k+ workspace paths on `@MainActor`.
            let topPaths = OrbitMacPaletteHelpers.selectTopEmptyQueryFiles(
                files: files,
                recents: quickRecents,
                gitStatus: gitStatus,
                limit: limit
            )
            return topPaths.map { path in
                let base = OrbitPathLogic.basename(path)
                let bonus = OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
                    + (gitStatus[path] != nil ? 10 : 0)
                return makeFileRow(
                    path: path,
                    base: base,
                    titleIndices: nil,
                    subtitleIndices: nil,
                    score: bonus
                )
            }
        }

        var scored: [OrbitMacPaletteRow] = []
        scored.reserveCapacity(min(files.count, limit * 2))

        for path in files {
            let base = OrbitPathLogic.basename(path)
            let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: base)
            let fullMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: path)
            guard baseMatch != nil || fullMatch != nil else { continue }

            let dir = (path as NSString).deletingLastPathComponent
            let dirHint = (dir.isEmpty || dir == ".") ? OrbitPathLogic.shortPath(store.activeCwd) : dir
            let dirMatchIndices: [Int]? = {
                guard baseMatch == nil, !dirHint.isEmpty else { return nil }
                return OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: dirHint)?.indices
            }()
            let exactOrPrefixBoost = Self.titleExactOrPrefixBoost(
                query: parsed.query,
                title: base,
                isCommand: false
            )
            let bestScore = max((baseMatch?.score ?? -10_000) + 40, fullMatch?.score ?? -10_000)
                + exactOrPrefixBoost
                + OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
            scored.append(
                makeFileRow(
                    path: path,
                    base: base,
                    titleIndices: baseMatch?.indices,
                    subtitleIndices: dirMatchIndices,
                    score: bestScore
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(scored.prefix(limit))
    }

    func buildMessageRows(query: String) -> [OrbitMacPaletteRow] {
        messageHits.prefix(12).enumerated().map { idx, hit in
            let rolePrefix: String = {
                switch hit.role.lowercased() {
                case "user": return OrbitL10n.tr("You")
                case "tool": return OrbitL10n.tr("Tool")
                default: return OrbitL10n.tr("Agent")
                }
            }()
            let title = hit.title.isEmpty ? hit.agentId : hit.title
            let metaParts = [rolePrefix, hit.hostName, hit.projectName].filter { !$0.isEmpty }
            let titleMatchScore = query.isEmpty ? 0 : (OrbitFuzzyMatcher.fuzzyMatch(query: query, target: title)?.score ?? 0)
            return OrbitMacPaletteRow(
                id: "msg:\(hit.hostId)::\(hit.agentId)::\(hit.seq)",
                section: .messages,
                title: title,
                subtitle: metaParts.joined(separator: " · "),
                keywords: "",
                icon: "text.magnifyingglass",
                provider: nil,
                shortcutHint: nil,
                badgeText: OrbitMacPaletteHelpers.relativeTimestamp(from: hit.updatedAtRfc3339) ?? "#\(hit.seq)",
                badgeTone: .info,
                isAttention: false,
                markedSnippet: hit.snippet,
                execution: .jumpToMessage(hostId: hit.hostId, agentId: hit.agentId, seq: hit.seq),
                score: 130 + max(0, 12 - idx) + max(0, titleMatchScore / 3)
            )
        }
    }

    /// Boosts exact, prefix, and word-boundary prefix matches so typing `"settings"` or `"terminal"`
    /// immediately promotes the matching command / target above weaker substring matches.
    static func titleExactOrPrefixBoost(query: String, title: String, isCommand: Bool) -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, !t.isEmpty else { return 0 }

        let cmdBonus = isCommand ? 130 : 0
        if t == q {
            return 340 + cmdBonus
        }
        if t.hasPrefix(q) {
            return 230 + cmdBonus
        }
        let words = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0 == q }) {
            return 210 + cmdBonus
        }
        if words.contains(where: { $0.hasPrefix(q) }) {
            return 145 + (isCommand ? 85 : 0)
        }
        return 0
    }

    func rankRows(_ rows: [OrbitMacPaletteRow], query: String, limit: Int) -> [OrbitMacPaletteRow] {
        guard !query.isEmpty else {
            return Array(rows.prefix(limit))
        }
        var out: [OrbitMacPaletteRow] = []
        out.reserveCapacity(min(rows.count, limit))
        for var row in rows {
            let titleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.title)
            let subtitleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.subtitle)
            let keywordMatch = row.keywords.isEmpty ? nil : OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.keywords)
            guard titleMatch != nil || subtitleMatch != nil || keywordMatch != nil else { continue }

            let baseScore = max(
                (titleMatch?.score ?? -10_000) + 60,
                max(
                    (subtitleMatch?.score ?? -10_000) + 12,
                    (keywordMatch?.score ?? -10_000)
                )
            )
            let boost = titleMatch != nil
                ? Self.titleExactOrPrefixBoost(
                    query: query,
                    title: row.title,
                    isCommand: row.section == .commands
                )
                : 0
            row.titleMatchIndices = titleMatch?.indices
            row.subtitleMatchIndices = subtitleMatch?.indices
            row.score = baseScore + boost + OrbitFuzzyMatcher.paletteRecencyBonus(id: row.id, recents: recents)
            out.append(row)
        }
        out.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(out.prefix(limit))
    }

    func rebuildResults(resetSelection: Bool) {
        let previousSelectedId: String? = (!resetSelection && flatRows.indices.contains(selectedIndex))
            ? flatRows[selectedIndex].id
            : nil

        let parsed = OrbitMacPaletteMode.parse(query)
        let mode = parsed.mode
        let body = parsed.body

        let commandRows = buildCommandRows()
        let sessionData = buildSessionAndHostRows()

        var nextSections: [OrbitMacPaletteSectionGroup] = []

        switch mode {
        case .commands:
            let ranked = rankRows(commandRows, query: body, limit: 60)
            if !ranked.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: ranked))
            }

        case .sessions:
            let attn = rankRows(sessionData.attention, query: body, limit: 12)
            let convs = rankRows(sessionData.conversations, query: body, limit: 30)
            let msgs = buildMessageRows(query: body)
            let hosts = rankRows(sessionData.hosts, query: body, limit: 12)
            let archived = rankRows(sessionData.archived, query: body, limit: 15)

            if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
            if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
            if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
            if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
            if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }

        case .files:
            let files = buildWorkspaceFileRows(queryBody: body, limit: 60)
            if !files.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
            }

        case .all:
            if body.isEmpty {
                var byId: [String: OrbitMacPaletteRow] = [:]
                for row in commandRows + sessionData.attention + sessionData.conversations + sessionData.hosts {
                    byId[row.id] = row
                }
                var recentRows: [OrbitMacPaletteRow] = []
                var recentIds: Set<String> = []
                for rid in recents {
                    if let matched = byId[rid] {
                        recentRows.append(
                            OrbitMacPaletteRow(
                                id: "recent:\(matched.id)",
                                section: .recent,
                                title: matched.title,
                                subtitle: matched.subtitle,
                                keywords: matched.keywords,
                                icon: matched.icon,
                                provider: matched.provider,
                                shortcutHint: matched.shortcutHint,
                                badgeText: matched.badgeText,
                                badgeTone: matched.badgeTone,
                                isAttention: matched.isAttention,
                                markedSnippet: nil,
                                execution: matched.execution
                            )
                        )
                        recentIds.insert(matched.id)
                        if recentRows.count >= 6 { break }
                    }
                }
                if !recentRows.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .recent, rows: recentRows))
                }
                let attn = Array(sessionData.attention.prefix(6))
                if !attn.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn))
                }
                let convs = Array(sessionData.conversations.filter { !recentIds.contains($0.id) }.prefix(8))
                if !convs.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs))
                }
                let cmds = Array(commandRows.filter { !recentIds.contains($0.id) }.prefix(12))
                if !cmds.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds))
                }
                let files = buildWorkspaceFileRows(queryBody: "", limit: 5)
                if !files.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
                }
                let hosts = Array(sessionData.hosts.filter { !recentIds.contains($0.id) }.prefix(5))
                if !hosts.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts))
                }
            } else {
                let cmds = rankRows(commandRows, query: body, limit: 14)
                let attn = rankRows(sessionData.attention, query: body, limit: 6)
                let convs = rankRows(sessionData.conversations, query: body, limit: 10)
                let files = buildWorkspaceFileRows(queryBody: body, limit: 10)
                let msgs = buildMessageRows(query: body)
                let hosts = rankRows(sessionData.hosts, query: body, limit: 6)
                let archived = rankRows(sessionData.archived, query: body, limit: 6)

                if !cmds.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds)) }
                if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
                if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
                if !files.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files)) }
                if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
                if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
                if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }

                // Rank sections dynamically by their best matching row score so high-scoring exact/prefix
                // commands (e.g. "settings", "terminal") surface at index 0 ahead of incidental hits.
                nextSections.sort { lhs, rhs in
                    let lhsBest = lhs.rows.first?.score ?? 0
                    let rhsBest = rhs.rows.first?.score ?? 0
                    if lhsBest != rhsBest {
                        return lhsBest > rhsBest
                    }
                    return lhs.kind.tieBreakPriority < rhs.kind.tieBreakPriority
                }
            }
        }

        let flattened = nextSections.flatMap(\.rows)
        sections = nextSections
        flatRows = flattened

        if let previousSelectedId,
           let preservedIdx = flattened.firstIndex(where: { $0.id == previousSelectedId }) {
            selectedIndex = preservedIdx
        } else if resetSelection {
            selectedIndex = 0
        } else {
            selectedIndex = flattened.isEmpty ? 0 : min(selectedIndex, flattened.count - 1)
        }
    }
}

// MARK: - Equatable Command Palette Row View (120Hz Leaf)

struct OrbitMacPaletteRowView: View, Equatable {
    let row: OrbitMacPaletteRow
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected && lhs.palette == rhs.palette
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                leadingGraphic
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        OrbitMacPaletteHelpers.attributedFuzzyText(
                            row.title,
                            indices: row.titleMatchIndices,
                            palette: palette,
                            baseColor: palette.fgPrimary,
                            baseWeight: isSelected ? .semibold : .medium,
                            fontSize: 13
                        )
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                    if let snippet = row.markedSnippet, !snippet.isEmpty {
                        Text(OrbitMacPaletteHelpers.attributedMarkedSnippet(snippet, palette: palette, fontSize: 11))
                            .lineLimit(2)
                            .truncationMode(.tail)
                    } else if !row.subtitle.isEmpty {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                row.subtitle,
                                indices: row.subtitleMatchIndices,
                                palette: palette,
                                baseColor: palette.fgMuted,
                                baseWeight: .regular,
                                fontSize: 11,
                                monospaced: row.section == .workspaceFiles
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if let badge = row.badgeText, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(badgeForeground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeBackground, in: Capsule())
                        .lineLimit(1)
                }

                if let hint = row.shortcutHint, !hint.isEmpty {
                    OrbitMacKbdBadge(hint, compact: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, row.markedSnippet == nil ? 7 : 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? (row.isAttention ? palette.warning.opacity(0.48) : palette.link.opacity(palette.isDark ? 0.28 : 0.22))
                            : Color.clear,
                        lineWidth: 0.75
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
    }

    @ViewBuilder
    private var leadingGraphic: some View {
        if let provider = row.provider {
            OrbitProviderIcon(provider: provider, size: 15)
        } else {
            Image(systemName: row.icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    row.isAttention
                        ? palette.warning
                        : (isSelected ? palette.fgPrimary : palette.fgMuted)
                )
        }
    }

    private var badgeForeground: Color {
        switch row.badgeTone {
        case .neutral: return palette.fgMuted
        case .warning: return palette.warning
        case .success: return palette.direct
        case .danger: return palette.danger
        case .info: return palette.accentSky
        }
    }

    private var badgeBackground: Color {
        switch row.badgeTone {
        case .neutral: return palette.subtleFill
        case .warning: return palette.warning.opacity(palette.isDark ? 0.18 : 0.12)
        case .success: return palette.direct.opacity(palette.isDark ? 0.18 : 0.12)
        case .danger: return palette.danger.opacity(palette.isDark ? 0.18 : 0.12)
        case .info: return palette.accentSky.opacity(palette.isDark ? 0.18 : 0.12)
        }
    }
}
