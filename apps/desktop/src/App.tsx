import {
  Suspense,
  lazy,
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { PanelLeft, PanelRight } from "lucide-react";
import { resyncAllAmbientAnimations } from "@/lib/animation-sync";
import { parseDetachedTerminalParams } from "@/lib/detached-terminal-params";
import { MarkdownThemeProvider } from "@/components/markdown-blocks";
import { ConnectionStatusBanner } from "@/components/layout/connection-status-banner";
import { TopBar } from "@/components/layout/top-bar";
import { GlobalZoomHudHost } from "@/components/layout/zoom-hud";
import {
  WorkspaceMotionProvider,
  useWorkspaceMotion,
} from "@/components/layout/workspace-motion";
import { WorkspaceSidePanel } from "@/components/side-panel/workspace-side-panel";
import { FleetSidebar } from "@/components/sidebar/fleet-sidebar";
import { StreamStage } from "@/components/stage/stream-stage";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { TooltipProvider } from "@/components/ui/overlays";
import { PanelErrorBoundary } from "@/components/ui/panel-error-boundary";
import { ResizeSash } from "@/components/ui/resize-sash";
import { ToastViewport } from "@/components/ui/toast-viewport";
import { installGlobalFileDropGuard } from "@/lib/drag/use-file-drop";
import { useI18n } from "@/lib/i18n";
import { SIDEBAR_DEFAULT_WIDTH_PX } from "@/lib/workspace-layout";
import {
  isConfirmDialogOpen,
  useActionShortcutDisplay,
  useGlobalErgonomicKeybindings,
} from "@/lib/keybindings";
import { orbitIpc, isMacDesktop } from "@/lib/orbit-ipc";
import {
  type ToastAction,
  type WorkspacePanelMode,
  orbitActions,
  useOrbitSelector,
} from "@/state/orbit-store";
import { handleIncomingReattachTerminalEvent } from "@/state/slices/terminal-slice";
import {
  SLASH_DIALOG_EVENT,
  type SlashCommandDialogRequest,
} from "@/lib/slash-dialog-events";
import { cn, prefersReducedMotion } from "@/lib/utils";

const LazyDetachedTerminalWindow = lazy(() =>
  import("@/components/detached-terminal-window").then((m) => ({
    default: m.DetachedTerminalWindow,
  })),
);
const LazySettingsView = lazy(() =>
  import("@/components/settings/settings-view").then((m) => ({
    default: m.SettingsView,
  })),
);
const LazyAutomationsView = lazy(() =>
  import("@/components/automations/automations-view").then((m) => ({
    default: m.AutomationsView,
  })),
);
const LazyPersonalAgentSetupCard = lazy(() =>
  import("@/components/personal-agent/personal-agent-setup-card").then((m) => ({
    default: m.PersonalAgentSetupCard,
  })),
);
const LazyCommandPalette = lazy(() =>
  import("@/components/command/command-palette").then((m) => ({
    default: m.CommandPalette,
  })),
);
const LazyQuickOpenFileDialog = lazy(() =>
  import("@/components/side-panel/quick-open-file-dialog").then((m) => ({
    default: m.QuickOpenFileDialog,
  })),
);
const LazyRemoteFolderPickerDialog = lazy(() =>
  import("@/components/sidebar/remote-folder-picker-dialog").then((m) => ({
    default: m.RemoteFolderPickerDialog,
  })),
);
const LazyExportTranscriptModal = lazy(() =>
  import("@/components/modals/export-transcript-modal").then((m) => ({
    default: m.ExportTranscriptModal,
  })),
);
const LazyGoalDialogs = lazy(() =>
  import("@/components/composer/goal-dialogs").then((m) => ({
    default: m.GoalDialogs,
  })),
);
const LazyCopyCodeBlocksModal = lazy(() =>
  import("@/components/modals/copy-code-blocks-modal").then((m) => ({
    default: m.CopyCodeBlocksModal,
  })),
);
const LazyWorktreeHandoffModal = lazy(() =>
  import("@/components/modals/worktree-handoff-modal").then((m) => ({
    default: m.WorktreeHandoffModal,
  })),
);
const LazyOnboardingGuide = lazy(() =>
  import("@/components/onboarding/onboarding-guide").then((m) => ({
    default: m.OnboardingGuide,
  })),
);
const LazyMediaPreviewModal = lazy(() =>
  import("@/components/viewers/media-preview-modal").then((m) => ({
    default: m.MediaPreviewModal,
  })),
);
const LazySlashCommandDialogs = lazy(() =>
  import("@/components/modals/slash-command-dialogs").then((m) => ({
    default: m.SlashCommandDialogs,
  })),
);

function PanelChunkFallback() {
  return (
    <div className="flex h-full min-h-[120px] w-full items-center justify-center">
      <OrbitSpinner size={16} />
    </div>
  );
}

const LazyGlobalOverlaysHost = memo(function LazyGlobalOverlaysHost() {
  const commandPaletteOpen = useOrbitSelector((s) => s.commandPaletteOpen);
  const quickOpenFilesOpen = useOrbitSelector((s) => s.quickOpenFilesOpen);
  const remoteFolderPickerOpen = useOrbitSelector((s) => s.remoteFolderPickerHostId !== null);
  const exportDialogOpen = useOrbitSelector((s) => s.exportDialogTarget !== null);
  const goalDialogsOpen = useOrbitSelector(
    (s) => s.goalEditDialogTarget !== null || s.goalReplaceConfirmTarget !== null,
  );
  const copyCodeBlocksOpen = useOrbitSelector((s) => s.copyCodeBlocksTarget !== null);
  const handoffDialogOpen = useOrbitSelector((s) => s.handoffDialogTarget !== null);
  const onboardingOpen = useOrbitSelector((s) => s.onboardingOpen);
  const mediaPreviewOpen = useOrbitSelector((s) => s.mediaPreviewTarget !== null);
  const [slashDialogReq, setSlashDialogReq] = useState<SlashCommandDialogRequest | null>(null);

  useEffect(() => {
    const onOpen = (e: Event) => {
      const detail = (e as CustomEvent<SlashCommandDialogRequest>).detail;
      if (detail) setSlashDialogReq(detail);
    };
    window.addEventListener(SLASH_DIALOG_EVENT, onOpen);
    return () => window.removeEventListener(SLASH_DIALOG_EVENT, onOpen);
  }, []);

  return (
    <Suspense fallback={null}>
      {commandPaletteOpen && <LazyCommandPalette />}
      {quickOpenFilesOpen && <LazyQuickOpenFileDialog />}
      {remoteFolderPickerOpen && <LazyRemoteFolderPickerDialog />}
      {exportDialogOpen && <LazyExportTranscriptModal />}
      {goalDialogsOpen && <LazyGoalDialogs />}
      {copyCodeBlocksOpen && <LazyCopyCodeBlocksModal />}
      {handoffDialogOpen && <LazyWorktreeHandoffModal />}
      {onboardingOpen && <LazyOnboardingGuide />}
      {mediaPreviewOpen && <LazyMediaPreviewModal />}
      {slashDialogReq && (
        <LazySlashCommandDialogs
          request={slashDialogReq}
          onClose={() => setSlashDialogReq(null)}
        />
      )}
    </Suspense>
  );
});

export default function App() {
  useEffect(() => installGlobalFileDropGuard(), []);

  const detachedTerminal = useMemo(
    () =>
      typeof window !== "undefined" ? parseDetachedTerminalParams(window.location.search) : null,
    [],
  );

  if (detachedTerminal) {
    return (
      <TooltipProvider>
        <Suspense fallback={<PanelChunkFallback />}>
          <LazyDetachedTerminalWindow {...detachedTerminal} />
          <GlobalToastHost />
        </Suspense>
      </TooltipProvider>
    );
  }

  return <MainDesktopApp />;
}

function MainDesktopApp() {
  const isDarkTheme = useOrbitSelector((s) => s.resolvedTheme === "dark");
  const activeView = useOrbitSelector((s) => s.activeView);
  const workspacePanel = useOrbitSelector((s) => s.workspacePanel);

  // Keep the workspace DOM and its original keyboard focus through the Settings transition.
  const isSettingsOpen = activeView === "settings";
  const [settingsMounted, setSettingsMounted] = useState(isSettingsOpen);
  const [settingsClosing, setSettingsClosing] = useState(false);

  const returnFocus = useRef<HTMLElement | null>(null);
  useLayoutEffect(() => {
    if (isSettingsOpen && !settingsMounted) {
      returnFocus.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    } else if (!isSettingsOpen && !settingsMounted && returnFocus.current) {
      if (returnFocus.current.isConnected && !document.querySelector('[aria-modal="true"]')) {
        returnFocus.current.focus({ preventScroll: true });
      }
      returnFocus.current = null;
    }
  }, [isSettingsOpen, settingsMounted]);

  useGlobalErgonomicKeybindings();

  useEffect(() => {
    void orbitActions.init();
  }, []);

  // Re-attach terminal tab into Side Panel when requested from a floating detached terminal window
  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | null = null;
    void orbitIpc
      .onReattachTerminal((payload) => {
        void handleIncomingReattachTerminalEvent(payload, {
          isActive: () => active,
          reattach: (hostId, terminalId, cwd, title, slot) =>
            orbitActions.reattachTerminalFromDetachedWindow(hostId, terminalId, cwd, title, slot),
          ack: (requestId, ok, error) =>
            orbitIpc.ackTerminalReattach(requestId, ok, error),
        });
      })
      .then((fn) => {
        if (!active) {
          fn();
        } else {
          unlisten = fn;
        }
      })
      .catch(() => undefined);
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  // Listen to native OS notification open / resolved action events
  useEffect(() => {
    let active = true;
    const unlisteners: Array<() => void> = [];
    void Promise.all([
      orbitIpc.onNativeNotificationOpen(({ host_id, agent_id }) => {
        if (!host_id) return;
        orbitActions.closeSettings();
        orbitActions.closeOnboardingGuide(false);
        if (agent_id) {
          orbitActions.selectAgent(host_id, agent_id);
        } else {
          orbitActions.selectHost(host_id);
        }
      }),
      orbitIpc.onNativeNotificationResolved(({ host_id }) => {
        if (host_id) {
          void orbitActions.reloadHostDetail(host_id, true);
        }
      }),
    ])
      .then((fns) => {
        if (!active) {
          for (const fn of fns) fn();
        } else {
          unlisteners.push(...fns);
        }
      })
      .catch(() => undefined);
    return () => {
      active = false;
      for (const fn of unlisteners) fn();
    };
  }, []);

  // Listen to native menu bar / system tray "New Conversation" action
  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | null = null;
    void orbitIpc
      .onTrayNewConversation(() => {
        orbitActions.closeSettings();
        orbitActions.closeOnboardingGuide(false);
        orbitActions.startNewThreadDraft();
      })
      .then((fn) => {
        if (!active) {
          fn();
        } else {
          unlisten = fn;
        }
      })
      .catch(() => undefined);
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  // Track OS/WebView internet connectivity & window foreground/background lifecycle
  useEffect(() => {
    if (typeof window === "undefined") return;
    const syncOnline = () => {
      orbitActions.setBrowserOffline(!navigator.onLine);
      if (navigator.onLine) {
        void orbitIpc.onNetworkChanged();
      }
    };
    const onFocus = () => void orbitIpc.onAppForeground();
    const syncVisibilityClass = () => {
      document.documentElement.classList.toggle(
        "orbit-window-hidden",
        document.visibilityState !== "visible",
      );
    };
    const onVisibility = () => {
      syncVisibilityClass();
      if (document.visibilityState === "visible") {
        window.requestAnimationFrame(() => resyncAllAmbientAnimations());
        void orbitIpc.onAppForeground();
      } else {
        orbitActions.flushPendingSeenMarks();
        void orbitIpc.onAppBackground();
      }
    };
    const onPageHide = () => {
      orbitActions.flushPendingSeenMarks();
    };
    syncOnline();
    syncVisibilityClass();
    window.addEventListener("offline", syncOnline);
    window.addEventListener("online", syncOnline);
    window.addEventListener("focus", onFocus);
    window.addEventListener("pagehide", onPageHide);
    window.addEventListener("beforeunload", onPageHide);
    document.addEventListener("visibilitychange", onVisibility);
    return () => {
      window.removeEventListener("offline", syncOnline);
      window.removeEventListener("online", syncOnline);
      window.removeEventListener("focus", onFocus);
      window.removeEventListener("pagehide", onPageHide);
      window.removeEventListener("beforeunload", onPageHide);
      document.removeEventListener("visibilitychange", onVisibility);
    };
  }, []);

  // Deterministic responsive viewport sync (`< 800px` auto-collapses, `>= 824px` restores desktop preference)
  useEffect(() => {
    orbitActions.updateViewportWidth(window.innerWidth);

    let rafId = 0;
    const onResize = () => {
      if (rafId) return;
      rafId = window.requestAnimationFrame(() => {
        rafId = 0;
        orbitActions.updateViewportWidth(window.innerWidth);
      });
    };

    window.addEventListener("resize", onResize);
    return () => {
      window.removeEventListener("resize", onResize);
      if (rafId) window.cancelAnimationFrame(rafId);
    };
  }, []);

  useEffect(() => {
    if (isSettingsOpen) {
      setSettingsMounted(true);
      setSettingsClosing(false);
      return;
    }
    if (settingsMounted) {
      if (prefersReducedMotion()) {
        setSettingsMounted(false);
        setSettingsClosing(false);
        return;
      }
      setSettingsClosing(true);
      const id = window.setTimeout(() => {
        setSettingsMounted(false);
        setSettingsClosing(false);
      }, 165);
      return () => window.clearTimeout(id);
    }
  }, [isSettingsOpen, settingsMounted]);

  return (
    <TooltipProvider>
      <MarkdownThemeProvider isDark={isDarkTheme}>
        {/* Centered Floating Settings Modal (`⌘,`) with Smooth Enter/Exit */}
        {settingsMounted && (
          <PanelErrorBoundary
            panelName="Settings"
            resetKey={activeView}
            className="fixed inset-0 z-40"
          >
            <Suspense fallback={null}>
              <LazySettingsView closing={settingsClosing} />
            </Suspense>
          </PanelErrorBoundary>
        )}

        {/* Main Workspace Shell coordinated by 100% GPU WorkspaceMotionProvider */}
        <WorkspaceMotionProvider>
          <WorkspaceShellLayout isSettingsOpen={settingsMounted} workspacePanel={workspacePanel} />
        </WorkspaceMotionProvider>

        {/* On-demand Command Palette (`⌘K`), Quick Open File (`⌘P`), Export & Code Picker */}
        <LazyGlobalOverlaysHost />

        {/* Isolated Toast & Undo Host so ephemeral toasts never re-render Settings or Workspace */}
        <GlobalToastHost />

        {/* Isolated Native Window Zoom bootstrap, event sync & ephemeral HUD */}
        <GlobalZoomHudHost />
      </MarkdownThemeProvider>
    </TooltipProvider>
  );
}

const GlobalToastHost = memo(function GlobalToastHost() {
  const toastNotice = useOrbitSelector((s) => s.toastNotice);
  const toastAction = useOrbitSelector((s) => s.toastAction);
  const lastArchivedUndo = useOrbitSelector((s) => s.lastArchivedUndo);

  const [renderedToast, setRenderedToast] = useState<string | null>(toastNotice);
  const [renderedToastAction, setRenderedToastAction] = useState<ToastAction | null>(toastAction);
  const [toastExiting, setToastExiting] = useState(false);
  const [toastRevision, setToastRevision] = useState(0);
  const renderedToastRef = useRef<string | null>(renderedToast);
  renderedToastRef.current = renderedToast;

  useEffect(() => {
    if (!lastArchivedUndo) return;
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      if (
        target &&
        (target.tagName === "INPUT" ||
          target.tagName === "TEXTAREA" ||
          target.isContentEditable)
      ) {
        return;
      }
      if (isConfirmDialogOpen()) {
        return;
      }
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && e.key.toLowerCase() === "z") {
        e.preventDefault();
        orbitActions.undoLastArchive();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [lastArchivedUndo]);

  useEffect(() => {
    if (toastNotice) {
      setRenderedToast(toastNotice);
      setRenderedToastAction(toastAction);
      setToastExiting(false);
      setToastRevision((r) => r + 1);
      return;
    }
    if (renderedToastRef.current) {
      if (prefersReducedMotion()) {
        setRenderedToast(null);
        setRenderedToastAction(null);
        setToastExiting(false);
        return;
      }
      setToastExiting(true);
      const id = window.setTimeout(() => {
        setRenderedToast(null);
        setRenderedToastAction(null);
        setToastExiting(false);
      }, 170);
      return () => window.clearTimeout(id);
    }
  }, [toastNotice, toastAction]);

  return (
    <ToastViewport
      key={toastRevision}
      message={renderedToast}
      action={renderedToastAction}
      undoEntry={lastArchivedUndo}
      exiting={toastExiting}
      onUndoArchive={() => orbitActions.undoLastArchive()}
    />
  );
});

const StableFleetSidebar = memo(function StableFleetSidebar() {
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  return (
    <PanelErrorBoundary panelName="Fleet Sidebar" compact resetKey={selectedHostId}>
      <FleetSidebar />
    </PanelErrorBoundary>
  );
});

const WorkspaceShellLayout = memo(function WorkspaceShellLayout({
  isSettingsOpen,
  workspacePanel,
}: {
  isSettingsOpen: boolean;
  workspacePanel: WorkspacePanelMode;
}) {
  const { t } = useI18n();
  const sidebarOpen = useOrbitSelector((s) => s.sidebarOpen);
  const sidePanelOpen = useOrbitSelector((s) => s.sidePanelOpen);
  const hasUnseenSidePanelActivity = useOrbitSelector(
    (s) => !s.sidePanelOpen && s.sidePanelUnseenTabIds.length > 0,
  );
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const isDraftNewSession = useOrbitSelector((s) => s.isDraftNewSession);
  const toggleSidebarShortcut = useActionShortcutDisplay("toggle_sidebar");
  const toggleSidePanelShortcut = useActionShortcutDisplay("toggle_side_panel");
  const [isResizingSidebar, setIsResizingSidebar] = useState(false);
  const sidebarElRef = useRef<HTMLDivElement | null>(null);

  const {
    isAnimating,
    hasSelectedHost,
    leftWidthCss,
    leftLayoutReserveCss,
    rightLayoutReserveCss,
    shellReserveTransition,
    leftVisible,
    leftTransform,
    leftTransition,
    setIsResizingLeft,
    onLeftTransitionEnd,
  } = useWorkspaceMotion();

  const isMac = isMacDesktop();

  const handleSidebarDragStart = useCallback(
    () => Math.round(sidebarElRef.current?.getBoundingClientRect().width ?? SIDEBAR_DEFAULT_WIDTH_PX),
    [],
  );

  const handleSidebarDragMove = useCallback((delta: number, startW: number) => {
    orbitActions.setSidebarWidth(startW + delta, false);
  }, []);

  const handleSidebarDragCommit = useCallback((delta: number, startW: number) => {
    orbitActions.setSidebarWidth(startW + delta, true);
  }, []);

  const handleSidebarDragCancel = useCallback((startW: number) => {
    orbitActions.setSidebarWidth(startW, false);
  }, []);

  const handleSidebarDraggingChange = useCallback(
    (dragging: boolean) => {
      setIsResizingSidebar(dragging);
      setIsResizingLeft(dragging);
    },
    [setIsResizingLeft],
  );

  const handleSidebarReset = useCallback(() => {
    orbitActions.resetSidebarWidth();
  }, []);

  const handleSidebarKeyboardStep = useCallback((mult: number) => {
    const cur = Math.round(
      sidebarElRef.current?.getBoundingClientRect().width ?? SIDEBAR_DEFAULT_WIDTH_PX,
    );
    orbitActions.setSidebarWidth(cur + mult * 16, true);
  }, []);

  return (
    <div inert={isSettingsOpen} className="bg-surface-base text-ink-primary relative flex h-screen w-screen overflow-clip">
        {/* Single Stationary Titlebar Sidebar Toggle (`⌘B`) — optically centered with macOS traffic lights */}
        <div
          className={cn(
            "pointer-events-none fixed top-0 z-30 flex h-(--orbit-titlebar-h) items-center",
            isMac ? "left-(--orbit-traffic-x) translate-y-[1px]" : "left-[12px]",
          )}
        >
          <IconButton
            size="md"
            tooltip={sidebarOpen ? "Hide sidebar" : "Show sidebar"}
            shortcut={toggleSidebarShortcut}
            onClick={() => orbitActions.toggleSidebar()}
            className="pointer-events-auto"
          >
            <PanelLeft className="size-[16px] stroke-[1.75]" />
          </IconButton>
        </div>

        {/* Single Stationary Top-Right Side Panel Toggle (`⌘\`) */}
        {hasSelectedHost && (
          <div
            className={cn(
              "pointer-events-none fixed top-0 right-[10px] z-30 flex h-(--orbit-titlebar-h) items-center",
              isMac && "translate-y-[1px]",
            )}
          >
            <IconButton
              size="md"
              active={sidePanelOpen}
              indicatorTone={hasUnseenSidePanelActivity ? "info" : "none"}
              tooltip={
                sidePanelOpen
                  ? t("topbar.hideSidePanel")
                  : hasUnseenSidePanelActivity
                    ? t("topbar.showSidePanelActivity")
                    : t("topbar.showSidePanel")
              }
              shortcut={toggleSidePanelShortcut}
              onClick={() => orbitActions.toggleSidePanel()}
              className="pointer-events-auto"
            >
              <PanelRight className="size-[16px] stroke-[1.75]" />
            </IconButton>
          </div>
        )}

        {/* 1. Left Unified Fleet Sidebar (`⌘B`) — Same-Hue Canvas + 1px Hairline Border */}
        <div
          ref={sidebarElRef}
          inert={!sidebarOpen}
          data-open={sidebarOpen ? "true" : "false"}
          data-animating={isAnimating ? "true" : "false"}
          data-resizing={isResizingSidebar ? "true" : "false"}
          onTransitionEnd={onLeftTransitionEnd}
          style={{
            width: leftWidthCss,
            transform: leftTransform,
            transition: leftTransition,
            visibility: leftVisible ? "visible" : "hidden",
          }}
          className={cn(
            "orbit-panel-left bg-surface-base border-border-subtle absolute inset-y-0 left-0 z-20 h-full shrink-0 overflow-hidden border-r [contain:layout_style] [backface-visibility:hidden]",
            !sidebarOpen && "pointer-events-none",
          )}
        >
          <StableFleetSidebar />

          {sidebarOpen && (
            <ResizeSash
              orientation="vertical"
              variant="edge-end"
              ariaLabel={t("sidebar.resizeAria")}
              title={t("sidebar.resizeHint")}
              onDragStart={handleSidebarDragStart}
              onDragMove={handleSidebarDragMove}
              onDragCommit={handleSidebarDragCommit}
              onDragCancel={handleSidebarDragCancel}
              onDraggingChange={handleSidebarDraggingChange}
              onReset={handleSidebarReset}
              onKeyboardStep={handleSidebarKeyboardStep}
            />
          )}
        </div>

        {/* 2. Center Narrative Stage (pure CSS variables when idle; coordinated motion on panel toggle) */}
        <div
          className="flex min-h-0 min-w-0 flex-1 flex-col overflow-clip"
          style={{
            paddingLeft: leftLayoutReserveCss,
            paddingRight: rightLayoutReserveCss,
            transition: shellReserveTransition,
          }}
        >
          <TopBar />
          <ConnectionStatusBanner />
          <main className="flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden">
            {workspacePanel === "automations" ? (
              <PanelErrorBoundary
                panelName="Automations"
                resetKey={`${selectedHostId ?? ""}:${workspacePanel}`}
              >
                <Suspense fallback={<PanelChunkFallback />}>
                  <LazyAutomationsView />
                </Suspense>
              </PanelErrorBoundary>
            ) : workspacePanel === "overview" ? (
              <PanelErrorBoundary
                panelName="Personal Agent"
                resetKey={`${selectedHostId ?? ""}:${workspacePanel}`}
              >
                <Suspense fallback={<PanelChunkFallback />}>
                  <LazyPersonalAgentSetupCard />
                </Suspense>
              </PanelErrorBoundary>
            ) : (
              <PanelErrorBoundary
                panelName="Conversation Stage"
                resetKey={`${selectedHostId ?? ""}:${selectedAgentId ?? ""}:${isDraftNewSession ? "draft" : "thread"}`}
              >
                <StreamStage />
              </PanelErrorBoundary>
            )}
          </main>
        </div>

        {/* 3. Unified Multi-Tab Right Side Panel — Pure GPU translate3d Layer */}
        <WorkspaceSidePanel />
      </div>
  );
});
