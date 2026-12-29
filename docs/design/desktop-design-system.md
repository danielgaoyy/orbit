# Orbit Desktop Design System — Orbital Quiet Precision

Canonical visual, typography, motion, and spatial token reference for Orbit Desktop (`apps/macos` and `OrbitAppleDesign`). Cross-platform UX and motion principles live in [`docs/design/README.md`](README.md).

---

## 1. Visual Direction

- **Aesthetic**: *Orbital Quiet Precision* — calm, monochrome-first engineering console.
- **Color Restraint**: Surfaces, borders, ink, and primary actions remain strictly monochrome along a cool-slate neutral axis (**OKLCH hue ~258°**). Color is reserved solely for:
  1. **Semantic Signals** (`success`, `warning`, `danger`, `info`),
  2. **Provider Marks** (Claude, Codex, Gemini, etc.), and
  3. **Subagent Animal Portraits** (stable specialist identity across timeline, crew, and approval dock).
- **Zero Duplication**: Every domain concept has at most 1–2 representations and never duplicates simultaneously on screen.

---

## 2. Tokens (`src/index.css`)

### 2.1 Neutral Surfaces (OKLCH 258°)

| Token | Light (`Alabaster Paper`) | Dark (`Obsidian Graphite`) | Usage |
| --- | --- | --- | --- |
| `--surface-recessed` | `#F5F6F8` | `#121318` | Code wells, terminal backdrop, diff panes, segmented tracks |
| `--surface-base` | `#FCFCFE` | `#17181E` | App canvas, sidebar, conversation stage, side-panel body, Settings |
| `--surface-raised` | `#FFFFFF` | `#20222B` | Cards, Composer shell, Queue strip, Overview HUD, DecisionDock |
| `--surface-overlay` | `#FFFFFF` | `#272A35` | Popovers, dropdowns, modals, tooltips, toasts |

### 2.2 Ink, Borders & Signals

| Token | Light | Dark | Usage |
| --- | --- | --- | --- |
| `--ink-primary` | `#14161D` | `#F1F2F7` | Primary prose, active titles, KPI figures |
| `--ink-secondary` | `#4A5060` | `#B2B6C7` | Descriptions, body metadata, secondary items |
| `--ink-tertiary` / `--ink-muted` | `#6E7487` | `#83889C` | Timestamps, counters, secondary badges |
| `--ink-faint` | `#969CAE` | `#5F6477` | Eyebrows, keyboard shortcuts, empty ticks |

- **Hairlines**: `--border-subtle` (dividers/rows), `--border-default` (controls/cards), `--border-strong` (focus/active).
- **Primary Action**: `--action-primary-bg` / `--action-primary-fg` / `--action-primary-hover` (high-contrast monochrome).
- **Signals (WCAG AA)**: `success` (`#0F7B55` / `#3ED598`), `warning` (`#B45309` / `#F5B749`), `danger` (`#C8283B` / `#F87171`), `info` (`#2563EB` / `#6FA8FF`).

---

## 3. Typography, Spacing & Motion Tokens

### 3.1 3-Tier All-Integer Typography Scale

Desktop sets `html { font-size: 13px }`; always use explicit `px` classes rather than uncalibrated `text-xs`/`text-sm`. Differentiate emphasis within a tier via ink tokens and weight (`font-medium` vs `font-normal`), never half-pixel sizes.

| Tier | Size / Leading | Role |
| --- | --- | --- |
| **T1 · Reading** | `15px` / `1.65` | Conversation prose (assistant Markdown, user prompt bubble), Composer input & inline directive |
| **T2 · Interface** | `13px` / `1.45` | Controls, rows, Trace steps, Subagent/Peer rows, Plan shelf, DecisionDock, Overview rows, code blocks (`20px` leading) |
| **T3 · Meta** | `11px` / `1.35` | Timestamps, section eyebrows, `DiffStat`, `Kbd`, counters (`done/total`), directory hints, line numbers, footers |

- **Monospace**: JetBrains Mono / SF Mono (`font-mono tabular-nums`) for code, diffs, paths, shortcuts, and numeric telemetry; inline code `0.88em`.
- **Headings**: Markdown headings use integer steps (`H1 20px`, `H2 17px`, `H3–H6 15px`); empty-state hero heading `24px`.
- **Orthogonal Typography & Window Zoom (`src/lib/typography.ts`, `src/index.css`)**:
  - Reading surfaces consume `--orbit-read-*` (`13–22px`, default `15px` / `1.65`) and `--orbit-font-content`.
  - Code surfaces scale from `codeFontSize` (`11–18px`, default `13px`): Markdown code blocks and CodeMirror consume `--orbit-code-size`; Diff and File Viewer lines consume `--orbit-code-pane-size` (`round(12 * codeSize / 13)`) and `--orbit-code-line` (`20px`).
  - Tailwind v4 arbitrary variable utilities must carry explicit CSS type hints (`text-(length:--orbit-*)`, `leading-(--orbit-*)`, `font-(family-name:--orbit-*)`, `max-h-(--orbit-*)`) so `tailwind-merge` never drops ink utilities.
  - Interface chrome stays fixed in `px` (never `rem`, never CSS `zoom`) and scales solely via native **Window Zoom** (`80%–150%` in `10%` steps via Tauri `WebviewWindow::set_zoom`, synced across `main` and `orbit-terminal-*`, excluding `orbit-browser-*`). On macOS (`html.orbit-mac`), `--orbit-zoom` compensates titlebar height and traffic-light offsets instantaneously with zero CSS transitions.

### 3.2 Layout & Radii

- **Spacing Grid**: `4px` base (`4 / 8 / 12 / 16 / 20 / 24 / 32`).
- **Radii (`--radius: 8px`)**: `rounded-sm` (`4px`), `rounded-md` (`6px`), `rounded-lg` (`8px`), `rounded-xl` (`12px`), `rounded-2xl` (`16px`), `rounded-[20px]` (Composer & user bubbles), `rounded-full` (avatars/dots).
- **Shell Geometry**: Left Sidebar `280px` (`240–420px`) · Stage Reading Column `max-w-[740px]` · Overview HUD `304px` · Right Side Panel `480px` (`320–1400px`).

### 3.3 Canonical Motion Tokens (`src/index.css`)

- **Curves**: `--ease-out-expo` (entrances & press), `--ease-out-quart` (opacity reveals), `--ease-panel` (structural panes), `--ease-exit` (crisp dismissals).
- **Durations**: `--dur-fast` (`110ms`), `--dur-ui` (`150ms`), `--dur-overlay` (`190ms`), `--dur-panel` (`240ms`; `--duration-panel-in: 260ms` / `--duration-panel-out: 225ms`), `--dur-exit` (`130ms`). Tooltips use `0ms` warm handoff via `data-instant`.
- **Rules**: Compositor-only (`transform`, `opacity`, GPU `scaleX` progress bars); atomic theme switches via `html.orbit-theme-switching`; pause ambient animations when hidden (`html.orbit-window-hidden`); honor `@media (prefers-reduced-motion: reduce)` across CSS, JS timers, and streaming reveals.

---

## 4. Reusable Primitives (`src/components/ui/`)

Always compose existing Base UI (`@base-ui/react`) and Orbit primitives before writing bespoke controls:

- **Base UI Core**: `Button`, `Badge`, `Card`, `Checkbox`, `Collapsible`, `Dialog`, `DropdownMenu`, `Empty`, `Field` (`FieldGroup` / `FieldLabel` / `FieldDescription` / `FieldError`), `Input`, `Item`, `Kbd` / `ShortcutKbd`, `Label`, `Marker`, `Popover`, `Progress`, `ScrollArea`, `Separator`, `SimpleTooltip`, `Switch`, `Textarea`, `Trace` (`TraceCollapsible` / `TraceLine` / `TraceIcon` / `TraceTitle` / `TraceDescription`).
- **Orbit Domain**: `IconButton`, `OrbitSpinner`, `Segmented`, `StatusIndicator` / `HostStatusIndicator`, `ListRow`, `AgentListItem`, `InlineRenameInput`, `ModelEffortPillPicker` + `cascading-flyout`, `StageRail*` primitives, `ContextBanner`, `DiffStat`, `ToastViewport`, `SubagentAvatar`, `ResizeSash`, `DragShield`, `DragGhost`, `DropIndicatorLine`.
- **Auto-Revalidation (`lib/auto-revalidate.ts`)**: `useAutoRevalidate` & `subscribeAppResume` multiplex window focus / visibility events (250 ms burst coalescing), visibility-paused polling, single-flight coalescing, and TTL gating.

---

## 5. Subagent Animal Portraits (`lib/subagent-avatar.ts`)

- 24 fixed animals in `SUBAGENT_AVATAR_ROSTER`; `assignSubagentCharacters()` deterministically assigns unique slots per sibling set.
- 64-unit inline SVG rendered at `18 / 20 / 24 / 28px`; centerline-spanning contours fuse into continuous closed paths (`fuseCenterlineSymmetric`) to avoid `x = 32` transform seams.
- Only visible active portraits animate (working hop `1160ms`, awaiting tilt `1560ms` + amber ring, blink `3400ms`); terminal, offscreen, hidden-window, and reduced-motion states remain upright.

---

## 6. Spatial & Interaction Contracts

### 6.1 Stage Reading Column & Media Viewing
- Resting bottom padding is `24px`; active foreground streaming adds a `32px` cushion absorbed by `TurnFooter` on turn end.
- Upward user scroll detaches sticky follow immediately; dock/shelf height changes compensate scroll without idle jumps. Expanding the trailing latest step disclosure preserves `stickToBottom = true`.
- Loading older conversation history preserves the position of a visible turn. Layout changes and scroll restoration do not request another page. Explicit outline and search jumps can load multiple pages to reach their target.
- `UserPromptBubble` and `ConversationUserBubble` collapse when clicking outside the bubble card.
- All image previews share the frameless `ImageLightbox` (`components/viewers/image-lightbox.tsx`) backed by Orbit's zero-Base64 loopback HTTP/1.1 Keep-Alive + Range server (`resolveMediaUrl`, with 96 MiB RAM + 512 MiB persistent chunk/file disk LRU cache, 10-way `256 KiB` pipelined streaming across lazy dedicated Relay E2EE media lanes, single-flight dedup, MP4 tail `moov` prefetch, active stream cancellation, and sandboxed SVG CSP). Remote inline images load compact server-side previews (`?preview=1&w=1280&q=82`) with calm recessed placeholders and upgrade progressively to full resolution in `ImageLightbox` and `FileViewerTab`; remote inline `<video>` cards default to instant click-to-play posters (`?poster=1`) and play via `?stream=preview` with a header `Fast` / `Original` toggle in `MediaPlayer`. Local files stream straight from disk.
- All local file saves and downloads across inline media cards, `ImageLightbox`, `MediaPlayer`, `PdfViewer`, Side Panel `FileViewerTab`, `DiagramLightbox` SVG exports, `ArtifactsTab`, conversation transcript exports, and host audit/diagnostic bundles route through one unified local Save-As pipeline (`lib/download-media.ts` → `save_media_file` / `save_local_file` / `save_exported_transcript`). On Desktop (Tauri), every surface opens an anchored native OS Save-As dialog (`NSSavePanel` sheet on macOS via `rfd`, native Save dialog on Windows/Linux) defaulting to local `~/Downloads` (`resolve_save_file_start_dir`) and writes atomically to the user's current machine (streaming remote files up to 2 GiB via `OrbitAppCore::download_media_to_local_path_async` and never relying on WKWebView `<a download>`). On Orbit Web, every surface falls back cleanly to browser URL/Blob downloads (fetching non-media workspace files via `readWorkspaceFile`).
- The full-history Outline Rail (`stage-outline-rail.tsx`) projects `SessionInsightsView.outline_prompts` (up to 17 ticks before folding) and auto-paginates when jumping to unloaded history.

### 6.2 Steps, Footers, Delegated Directives & Parallel View Parity
- `StreamStage`, `SubagentTab`, and `AgentStagePane` share `TurnStageSection`, `getTurnFooter`, `getTurnTopGapPx`, and `StageActivityWave`.
- Folded steps compose `Trace`; compaction renders `CompactingStatusRow` → `CompactionMilestoneRow`; wakeups use `Marker`; contiguous transient API retries coalesce into a single `StageNoticeSegment`. All inline alert/notice rows top-align (`items-start`) with an `h-[1lh]` icon box.
- Live step groups display `[active tool icon or pulsing 13px Brain] [label] [elapsed]` without step counts, middle dots, or inline stop/steer clutter. Pure tool-only completed turns fold behind a single `Worked for {duration}` disclosure; groups of `> 12` steps show the latest 8 with a top `Show N earlier steps` reveal.
- **Delegated Prompt Bubbles**: Across all 4 clients, incoming direct agent directives (`visibility: "direct_prompt_bubble"`), provider-native subagent prompts, and legacy turn-0 child prompts reuse the right-aligned elevated `UserPromptBubble` surface (without Undo/Rewind) paired with a quiet `11px` top-right provenance label (`From {source}` with clickable `↗` when navigable). Routine `dispatched`/`settled` labels stay silent. On primary user-facing conversations (`SessionTier::Conversation`), inter-agent `peer_message` chatter and follow-up direct messages from non-router agents classify as `AgentMessageVisibility::Hidden` and stay inline/coalesced so subagent/peer callbacks never pollute the main chat stream or outline rail, while genuine top-down/external dispatches (`initial_prompt`, `workspace_broadcast`, external triggers, Personal Router directives) and delegated subagent timelines keep their bubble attribution.
- **Personal Agent & Activity Wave**: Background completion callbacks on Personal Agent timelines open assistant turns with a clickable source tag and collapsed detail disclosure instead of impersonating user bubbles. `StageActivityWave` shows a text-only shimmer summary at the stream tail and suppresses non-blocking waits while the foreground turn is streaming (blocking `awaiting_permission` subagents always surface immediately).

### 6.3 Composer Dock Stack
- Reading column stacks `QuotaFailoverStrip` → `DecisionDock` → `ComposerPlanShelf` → `ComposerQueueStrip` → `OmniComposer` at `740px` max width.
- `OmniComposer` keeps a single stationary circular right action slot (`■` when busy with empty draft, transitioning in-place to `↑` when sendable — never side-by-side Stop + Send).
- Below `.composer-surface`, `ComposerFooterBar` (`min-h-[24px]`, collapsing to zero when empty) groups click-only persistent Base UI popovers with bar-wide mutual exclusion: `ComposerBranchPill` on the left; customizable `ComposerTelemetryPill` (Session Stats + Token Usage & Cost), unified weekly-quota & multi-account `ComposerQuotaPill` (fixed weekly remaining % for the active model pool, calm short account label when `>= 2` accounts are signed in, inline per-session switching / per-draft account override / `new_only` default toggle / `+ Sign in another account` mounting `AccountLoginDialog` outside `</Popover>`), and docked `ContextOccupancyPill` on the right.
- `ComposerPlanShelf` is the sole desktop plan surface (matching Antigravity's per-request `update_steps` checklist): auto-opens for new active plans, yields to pending decisions, collapses into a calm dismissible single-line pill on completion or turn stop (without synthetic `(paused)` labels or auto-dismiss timers), hides cold-opened historical stopped plans, and retires any previous-turn plan on the next turn.

### 6.4 Overview HUD, TopBar & Sidebar
- `StageOverviewPanel` and `PersonalAgentBriefingRail` share `StageRailShell` (`304px` docked / narrow popover) and `AgentListItem` (strict 2-line row: 13px truncated title + 11px `[ProviderIcon] Model Effort · Status`).
- `TopBar` stays strictly single-row `40px`: curated/multi-session workspaces render `[≡ N ▾]` directory trigger (`⌘E`) + Chrome-style session tabs (`112–196px`, active `×` close/archive with right-neighbor focus semantics, `⌘+Click` split, `⌘⌥←/→` flip) + `+` new session. The right side keeps `...` and the `LayoutList` Overview toggle with a single reason-accurate semantic dot when hidden.
- Desktop silently checks for releases once the fleet is ready and revalidates on a six-hour interval. A small update action appears at the top right when an upgrade is available. The arrow updates this computer. With remote hosts, the adjacent menu offers local and fleet updates. When only remote upgrades are available, the arrow opens that menu with local update disabled. Fleet updates run remote upgrades before Desktop.
- Sidebar `Needs Attention` and `Pinned` share `SidebarConversationRow` and deduplicate below. Curated Workspaces default to a single `30px` row showing title, highest-priority signal, and trailing `N ▾` directory popover trigger.
- Child subagents open into a reusable Right Side Panel `Crew` slot (`SubagentTab`, `32px` semantic context header with ancestor lineage popover and sibling stepper). See [`side-panel.md`](side-panel.md).

### 6.5 Desktop Settings & Silent SWR
- Settings opens as a centered floating modal (`min(1180px, 92vw) × min(820px, 88vh)`) over the mounted `inert` workspace with a `240px` rail holding all 16 single-noun destinations across 4 groups (`Preferences`, `Fleet & Sync`, `Agents & Safety`, `Context & Extensions`) and anchored search with `1.2s` target highlight.
- Settings → Agents simplifies to Installed Engines (including Hermes as a first-class engine with quick `Accounts`, inline one-click `Install` / `Uninstall` / `Update`, and guided `Sign in` actions), Personal Agent, Orchestrator / Task Routing, Runtime, and compact Profiles — removing the 35-agent ACP Registry wall and `"ACP"` jargon from Desktop UI.
- **Minimalist 1-Step Welcome & Inline Launchpad 0-CLI Install Card**: Desktop and native macOS auto-connect the local engine silently in the background (`ensure_local_daemon_ready_async`) and present a single-step Welcome Guide (`OnboardingGuide` / `OrbitMacOnboardingSheet`) displaying quiet local-engine status plus shared one-click CLI installation and guided sign-in (`CliSetupList`). Dismissing Welcome never strands a 0-CLI user: `NewSessionLaunchpad` renders an inline `LaunchpadCliInstallCard` until at least one coding CLI is detected (via Orbit install or external terminal install), then seamlessly transitions to `OmniComposer` with zero restart. `ComposerHeroHeader` labels project-free sessions `Quick Chat` and omits the `Local / Worktree` pill outside Git repositories.
- Hermes sign-in, active-credential switching, and removal live together in `Settings → Usage` (`HermesCredentialsSection`) and inline inside `ComposerModelPicker` (with `<AccountLoginDialog>` mounted outside `<Popover>` so closing the popover cannot cancel sign-in). Model labels strip verbose provider prefixes (`formatHermesModelDisplay`) and display compact provider badges alongside provider filter pills.
- Resource editors slide out as `480px` right drawers inside the modal frame; host-scoped pages show a `44px` host/transport selector bar when multiple or remote hosts exist.
- Under `Usage`, live subscription quotas tier by `QuotaProbeStatus`, cluster multi-group providers in responsive `@lg:grid-cols-2` layouts, and promote Spend/Daily Usage when no active subscription quotas exist.
- **Zero resting manual Refresh buttons**: Views stay fresh via live daemon events + `useAutoRevalidate`, reserving explicit actions for genuine errors (`Retry`) or domain commands (`Reconnect`, `Sync Now`, `Audit Verify`, CLI Harness `Update`/`Update all`, live model probe via `RotateCw` in `Settings → Agents` and `ComposerModelPicker`, and `Pull latest` recommended routing).

### 6.6 Unified Drag, Resize & Drop Contract
- All drag surfaces use Pointer Events (`lib/drag/`: `usePointerDrag`, `useEdgeAutoScroll`, `useInlineSortable`, `useSidebarDrag`, `useFileDrop`, `usePanZoom`) with portaled `<DragShield />` / `<DragGhost />`, `.drag-lifted-surface` elevation, `Escape` / `pointercancel` / `window.blur` rollback, and `prefers-reduced-motion` instant commit.
- `ResizeSash` provides `6px` hit tracks with `1.5px` monochrome lines, double-click reset, `Escape` rollback, and arrow-key nudging.
- External OS file drops (`useFileDrop`) route cleanly across the Conversation Stage and `OmniComposer` with Tauri `dragDropEnabled: false` + `installGlobalFileDropGuard()`.
