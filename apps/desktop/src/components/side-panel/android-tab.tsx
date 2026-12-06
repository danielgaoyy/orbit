import {
  memo,
  type PointerEvent as ReactPointerEvent,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import {
  ArrowLeft,
  Circle,
  CornerDownLeft,
  Globe,
  Play,
  RotateCw,
  Smartphone,
  Square,
} from "lucide-react";
import { useI18n } from "@/lib/i18n";
import {
  type AndroidActionRequest,
  type AndroidDeviceSnapshot,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { type SidePanelTab, orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

const QUICK_ANDROID_URLS = [
  "http://localhost:3000",
  "http://localhost:5173",
  "http://localhost:8080",
];

const SPECIAL_KEY_MAP: Readonly<Record<string, string>> = {
  Backspace: "BACKSPACE",
  Delete: "DELETE",
  Enter: "ENTER",
  Tab: "TAB",
  Escape: "ESCAPE",
  ArrowUp: "ARROW_UP",
  ArrowDown: "ARROW_DOWN",
  ArrowLeft: "ARROW_LEFT",
  ArrowRight: "ARROW_RIGHT",
  Home: "MOVE_HOME",
  End: "MOVE_END",
};

function normalizeAndroidUrl(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(trimmed)) return trimmed;
  if (/^:\d{2,5}(\/.*)?$/.test(trimmed)) return `http://localhost${trimmed}`;
  if (/^(?:localhost|127\.0\.0\.1|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+)(?::\d+)?(\/.*)?$/i.test(trimmed)) {
    return `http://${trimmed}`;
  }
  return `https://${trimmed}`;
}

export const AndroidTab = memo(function AndroidTab({
  tab,
  visible = true,
}: {
  tab: SidePanelTab;
  visible?: boolean;
}) {
  const { t } = useI18n();
  const selectedHostId = tab.hostId ?? null;
  const hostOnline = useOrbitSelector((s) =>
    selectedHostId
      ? Boolean(
          s.fleet.hosts
            .find((h) => h.host_id === selectedHostId)
            ?.connection_state.startsWith("online_"),
        )
      : false,
  );

  const [snapshot, setSnapshot] = useState<AndroidDeviceSnapshot | null>(null);
  const [busy, setBusy] = useState(false);
  const [starting, setStarting] = useState(false);
  const [urlInput, setUrlInput] = useState(tab.url ?? "");
  const [textInput, setTextInput] = useState("");
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const imgRef = useRef<HTMLImageElement | null>(null);
  const canvasWrapRef = useRef<HTMLDivElement | null>(null);
  const hiddenKeyboardRef = useRef<HTMLInputElement | null>(null);
  const composingRef = useRef(false);
  const inFlightRef = useRef(false);
  const actionQueueRef = useRef<Promise<void>>(Promise.resolve());
  const textBufferRef = useRef("");
  const textFlushTimerRef = useRef<number | null>(null);
  const wheelTimerRef = useRef<number | null>(null);
  const wheelAccumRef = useRef({ dy: 0, x: 0.5, y: 0.5 });
  const dragStartRef = useRef<{ x: number; y: number; clientX: number; clientY: number } | null>(
    null,
  );

  const refreshStatus = useCallback(
    async (includeFrame = true) => {
      if (!selectedHostId || !hostOnline || inFlightRef.current) return;
      inFlightRef.current = true;
      try {
        const res = await orbitIpc.getAndroidStatus(selectedHostId, includeFrame);
        setSnapshot(res.status);
        if (res.status.error) {
          setErrorMsg(res.status.error);
        } else {
          setErrorMsg(null);
        }
      } catch (err) {
        setErrorMsg(String(err));
      } finally {
        inFlightRef.current = false;
      }
    },
    [selectedHostId, hostOnline],
  );

  const runActionImmediate = useCallback(
    async (action: AndroidActionRequest) => {
      if (!selectedHostId) return;
      inFlightRef.current = true;
      setBusy(true);
      try {
        const res = await orbitIpc.executeAndroidAction({
          hostId: selectedHostId,
          action,
          includeFrame: true,
        });
        setSnapshot(res.status);
        setErrorMsg(res.status.error ?? null);
      } catch (err) {
        const msg = String(err);
        setErrorMsg(msg);
        orbitActions.showToast(msg);
      } finally {
        setBusy(false);
        inFlightRef.current = false;
      }
    },
    [selectedHostId],
  );

  const enqueueAction = useCallback(
    (action: AndroidActionRequest) => {
      const next = actionQueueRef.current.then(() => runActionImmediate(action));
      actionQueueRef.current = next.then(
        () => undefined,
        () => undefined,
      );
      return next;
    },
    [runActionImmediate],
  );

  const flushBufferedText = useCallback(() => {
    if (textFlushTimerRef.current !== null) {
      window.clearTimeout(textFlushTimerRef.current);
      textFlushTimerRef.current = null;
    }
    const pending = textBufferRef.current;
    textBufferRef.current = "";
    if (!pending) return;
    void enqueueAction({ kind: "type_text", text: pending, submit: false });
  }, [enqueueAction]);

  const queueDirectText = useCallback(
    (chunk: string) => {
      if (!chunk) return;
      textBufferRef.current += chunk;
      if (textBufferRef.current.length >= 80) {
        flushBufferedText();
        return;
      }
      if (textFlushTimerRef.current === null) {
        textFlushTimerRef.current = window.setTimeout(flushBufferedText, 60);
      }
    },
    [flushBufferedText],
  );

  useEffect(() => {
    return () => {
      if (textFlushTimerRef.current !== null) window.clearTimeout(textFlushTimerRef.current);
      if (wheelTimerRef.current !== null) window.clearTimeout(wheelTimerRef.current);
    };
  }, []);

  // Poll live Android frames when visible and online
  useEffect(() => {
    if (!visible || !selectedHostId || !hostOnline) return;
    void refreshStatus(true);
    const interval = window.setInterval(() => {
      if (document.documentElement.classList.contains("orbit-window-hidden")) return;
      void refreshStatus(true);
    }, 420);
    return () => window.clearInterval(interval);
  }, [visible, selectedHostId, hostOnline, refreshStatus]);

  // Open initial URL if passed via tab.url
  useEffect(() => {
    const incoming = (tab.url ?? "").trim();
    if (!incoming) return;
    setUrlInput(incoming);
    if (selectedHostId && hostOnline) {
      const normalized = normalizeAndroidUrl(incoming);
      if (normalized) {
        void enqueueAction({ kind: "open_url", url: normalized });
      }
    }
  }, [tab.url]); // eslint-disable-line react-hooks/exhaustive-deps

  const mapPointerToUnit = useCallback(
    (clientX: number, clientY: number): { x: number; y: number } | null => {
      const img = imgRef.current;
      if (!img) return null;
      const rect = img.getBoundingClientRect();
      const cw = img.clientWidth;
      const ch = img.clientHeight;
      const nw = img.naturalWidth || snapshot?.width || 720;
      const nh = img.naturalHeight || snapshot?.height || 1560;
      if (rect.width <= 0 || rect.height <= 0 || cw <= 0 || ch <= 0 || nw <= 0 || nh <= 0) {
        return null;
      }
      const scale = Math.min(cw / nw, ch / nh);
      const renderedW = nw * scale;
      const renderedH = nh * scale;
      const offsetX = (cw - renderedW) / 2;
      const offsetY = (ch - renderedH) / 2;
      const localX = clientX - rect.left - offsetX;
      const localY = clientY - rect.top - offsetY;
      if (localX < 0 || localY < 0 || localX > renderedW || localY > renderedH) {
        return null;
      }
      const clamp01 = (v: number) => Math.max(0, Math.min(1, v));
      return {
        x: clamp01(localX / renderedW),
        y: clamp01(localY / renderedH),
      };
    },
    [snapshot?.width, snapshot?.height],
  );

  useEffect(() => {
    const el = canvasWrapRef.current;
    if (!el || !snapshot?.connected) return;
    const onWheel = (ev: WheelEvent) => {
      const pt = mapPointerToUnit(ev.clientX, ev.clientY);
      if (!pt) return;
      ev.preventDefault();
      wheelAccumRef.current.x = pt.x;
      wheelAccumRef.current.y = pt.y;
      wheelAccumRef.current.dy = Math.max(
        -2400,
        Math.min(2400, wheelAccumRef.current.dy + ev.deltaY),
      );
      if (wheelTimerRef.current === null) {
        wheelTimerRef.current = window.setTimeout(() => {
          wheelTimerRef.current = null;
          const { dy, x, y } = wheelAccumRef.current;
          wheelAccumRef.current = { dy: 0, x: 0.5, y: 0.5 };
          if (Math.abs(dy) < 4) return;
          void enqueueAction({ kind: "wheel", x, y, delta_y: dy });
        }, 70);
      }
    };
    el.addEventListener("wheel", onWheel, { passive: false });
    return () => el.removeEventListener("wheel", onWheel);
  }, [enqueueAction, mapPointerToUnit, snapshot?.connected]);

  const handlePointerDown = (e: ReactPointerEvent<HTMLImageElement>) => {
    if (e.button !== 0 || !snapshot?.connected) return;
    const pt = mapPointerToUnit(e.clientX, e.clientY);
    if (!pt) return;
    e.currentTarget.setPointerCapture(e.pointerId);
    dragStartRef.current = { x: pt.x, y: pt.y, clientX: e.clientX, clientY: e.clientY };
  };

  const handlePointerUp = (e: ReactPointerEvent<HTMLImageElement>) => {
    const start = dragStartRef.current;
    dragStartRef.current = null;
    if (!start || !snapshot?.connected) return;
    const end = mapPointerToUnit(e.clientX, e.clientY) ?? { x: start.x, y: start.y };
    const distPx = Math.hypot(e.clientX - start.clientX, e.clientY - start.clientY);
    flushBufferedText();
    if (distPx >= 8) {
      void enqueueAction({
        kind: "swipe",
        x: start.x,
        y: start.y,
        to_x: end.x,
        to_y: end.y,
        duration_ms: 220,
      });
    } else {
      hiddenKeyboardRef.current?.focus({ preventScroll: true });
      void enqueueAction({ kind: "tap", x: start.x, y: start.y });
    }
  };

  const handleStartEmulator = async () => {
    if (!selectedHostId || starting) return;
    setStarting(true);
    try {
      await enqueueAction({ kind: "ensure_started" });
    } finally {
      setStarting(false);
    }
  };

  const submitUrl = () => {
    const normalized = normalizeAndroidUrl(urlInput);
    if (!normalized) return;
    setUrlInput(normalized);
    flushBufferedText();
    void enqueueAction({ kind: "open_url", url: normalized });
  };

  const submitBarText = () => {
    const val = textInput;
    if (!val) return;
    setTextInput("");
    flushBufferedText();
    void enqueueAction({ kind: "type_text", text: val, submit: false });
  };

  const frameDataUri = useMemo(() => {
    if (!snapshot?.frame_base64) return null;
    const mime = snapshot.frame_mime || "image/jpeg";
    return `data:${mime};base64,${snapshot.frame_base64}`;
  }, [snapshot?.frame_base64, snapshot?.frame_mime]);

  const isConnected = Boolean(snapshot?.connected);

  return (
    <div
      className={cn(
        "orbit-stage-enter flex min-h-0 flex-1 flex-col overflow-hidden",
        !visible && "hidden",
      )}
    >
      {/* Top 38px Android Navigation & URL Bar */}
      <div className="border-border bg-sidebar flex h-[38px] shrink-0 items-center gap-1.5 border-b px-2.5">
        <div className="flex shrink-0 items-center gap-0.5">
          <button
            type="button"
            title={t("sidePanel.androidBack")}
            disabled={!isConnected}
            onClick={() => {
              flushBufferedText();
              void enqueueAction({ kind: "press_key", key: "BACK" });
            }}
            className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[24px] w-[24px] cursor-pointer items-center justify-center rounded-md transition-colors disabled:cursor-default disabled:opacity-35"
          >
            <ArrowLeft className="h-[13.5px] w-[13.5px]" />
          </button>
          <button
            type="button"
            title={t("sidePanel.androidHome")}
            disabled={!isConnected}
            onClick={() => {
              flushBufferedText();
              void enqueueAction({ kind: "press_key", key: "HOME" });
            }}
            className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[24px] w-[24px] cursor-pointer items-center justify-center rounded-md transition-colors disabled:cursor-default disabled:opacity-35"
          >
            <Circle className="h-[11.5px] w-[11.5px]" />
          </button>
          <button
            type="button"
            title={t("sidePanel.androidRecents")}
            disabled={!isConnected}
            onClick={() => {
              flushBufferedText();
              void enqueueAction({ kind: "press_key", key: "RECENTS" });
            }}
            className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[24px] w-[24px] cursor-pointer items-center justify-center rounded-md transition-colors disabled:cursor-default disabled:opacity-35"
          >
            <Square className="h-[11.5px] w-[11.5px]" />
          </button>
        </div>

        <form
          onSubmit={(e) => {
            e.preventDefault();
            submitUrl();
          }}
          className="border-border bg-canvas focus-within:border-foreground/20 flex h-[26px] min-w-0 flex-1 items-center gap-1.5 rounded-lg border px-2 transition-colors"
        >
          <Globe className="text-muted-foreground h-[12.5px] w-[12.5px] shrink-0 opacity-75" />
          <input
            type="text"
            value={urlInput}
            onChange={(e) => setUrlInput(e.target.value)}
            placeholder={t("sidePanel.androidUrlPlaceholder")}
            className="text-foreground placeholder:text-muted-foreground min-w-0 flex-1 bg-transparent font-mono text-[11.5px] outline-none"
          />
        </form>

        <button
          type="button"
          title={t("sidePanel.refreshSnapshot")}
          disabled={!selectedHostId || busy}
          onClick={() => void refreshStatus(true)}
          className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[24px] w-[24px] shrink-0 cursor-pointer items-center justify-center rounded-md transition-colors disabled:cursor-default disabled:opacity-35"
        >
          <RotateCw className={cn("h-[13px] w-[13px]", busy && "animate-spin")} />
        </button>
      </div>

      {/* Live Device Activity Strip */}
      {isConnected && snapshot && (
        <div className="border-border bg-sidebar/60 flex h-[28px] shrink-0 items-center justify-between gap-2 border-b px-2.5 text-[11px]">
          <div className="flex min-w-0 items-center gap-1.5">
            <span className="h-1.5 w-1.5 shrink-0 rounded-full bg-emerald-500" />
            <span className="text-muted-foreground truncate font-mono text-[10.5px]">
              {snapshot.top_activity || snapshot.serial}
            </span>
          </div>
          <span className="text-muted-foreground shrink-0 font-mono text-[10.5px] tabular-nums">
            {snapshot.width}×{snapshot.height}
          </span>
        </div>
      )}

      {/* Main Interactive Android Screen Stage */}
      <div
        ref={canvasWrapRef}
        className="bg-canvas relative flex min-h-0 flex-1 flex-col items-center justify-center overflow-hidden p-3"
      >
        {isConnected && frameDataUri ? (
          <div className="relative flex max-h-full max-w-full items-center justify-center">
            <img
              ref={imgRef}
              src={frameDataUri}
              alt={snapshot?.top_activity || "Android Emulator"}
              draggable={false}
              onPointerDown={handlePointerDown}
              onPointerUp={handlePointerUp}
              onPointerCancel={() => {
                dragStartRef.current = null;
              }}
              className="border-border block max-h-full max-w-full cursor-pointer rounded-xl border bg-black object-contain shadow-sm select-none"
            />
            <input
              ref={hiddenKeyboardRef}
              aria-label="Android keyboard input"
              tabIndex={-1}
              autoComplete="off"
              autoCorrect="off"
              autoCapitalize="off"
              spellCheck={false}
              className="pointer-events-none absolute top-0 left-0 h-px w-px border-0 p-0 opacity-0"
              onCompositionStart={() => {
                composingRef.current = true;
              }}
              onCompositionEnd={(ev) => {
                composingRef.current = false;
                const val = ev.currentTarget.value;
                ev.currentTarget.value = "";
                if (val) queueDirectText(val);
              }}
              onInput={(ev) => {
                if (composingRef.current) return;
                const val = ev.currentTarget.value;
                ev.currentTarget.value = "";
                if (val) queueDirectText(val);
              }}
              onPaste={(ev) => {
                const pasted = ev.clipboardData?.getData("text");
                if (!pasted) return;
                ev.preventDefault();
                ev.currentTarget.value = "";
                queueDirectText(pasted);
                flushBufferedText();
              }}
              onBlur={(ev) => {
                composingRef.current = false;
                ev.currentTarget.value = "";
                flushBufferedText();
              }}
              onKeyDown={(ev) => {
                if (composingRef.current || ev.nativeEvent.isComposing) return;
                if ((ev.metaKey || ev.ctrlKey) && !ev.altKey && ev.key.toLowerCase() === "a") {
                  ev.preventDefault();
                  flushBufferedText();
                  void enqueueAction({ kind: "press_key", key: "SELECT_ALL" });
                  return;
                }
                if (ev.metaKey || ev.ctrlKey || ev.altKey) return;
                const mapped = SPECIAL_KEY_MAP[ev.key];
                if (!mapped) return;
                ev.preventDefault();
                flushBufferedText();
                void enqueueAction({ kind: "press_key", key: mapped });
              }}
            />
          </div>
        ) : (
          <div className="flex flex-1 flex-col items-center justify-center gap-4 px-6 py-10 text-center">
            <div className="bg-muted text-muted-foreground inline-flex size-10 items-center justify-center rounded-xl">
              <Smartphone className="h-5 w-5 stroke-[1.6]" />
            </div>
            <div className="flex flex-col gap-1">
              <div className="text-foreground text-[13.5px] font-medium">
                {t("sidePanel.androidOfflineTitle")}
              </div>
              <div className="text-muted-foreground max-w-xs text-[12px] leading-relaxed">
                {errorMsg || t("sidePanel.androidOfflineDesc")}
              </div>
            </div>
            <button
              type="button"
              disabled={!selectedHostId || !hostOnline || starting}
              onClick={() => void handleStartEmulator()}
              className="bg-foreground text-background hover:opacity-90 inline-flex cursor-pointer items-center gap-1.5 rounded-lg px-3 py-1.5 text-[12px] font-medium transition-opacity disabled:cursor-default disabled:opacity-45"
            >
              <Play className="h-3.5 w-3.5" />
              <span>
                {starting ? t("sidePanel.androidStarting") : t("sidePanel.androidStartEmulator")}
              </span>
            </button>
            <div className="flex max-w-sm flex-wrap items-center justify-center gap-1.5">
              {QUICK_ANDROID_URLS.map((u) => (
                <button
                  key={u}
                  type="button"
                  disabled={!selectedHostId || !hostOnline}
                  onClick={() => {
                    setUrlInput(u);
                    void (async () => {
                      await enqueueAction({ kind: "ensure_started" });
                      await enqueueAction({ kind: "open_url", url: u });
                    })();
                  }}
                  className="border-border hover:bg-accent text-muted-foreground hover:text-foreground inline-flex cursor-pointer items-center gap-1.5 rounded-lg border px-2.5 py-1 font-mono text-[11.5px] transition-colors disabled:opacity-45"
                >
                  <span>{u.replace(/^https?:\/\//, "")}</span>
                </button>
              ))}
            </div>
          </div>
        )}
      </div>

      {/* Bottom Quick Text / Chinese / Password Input Bar */}
      {isConnected && (
        <form
          onSubmit={(e) => {
            e.preventDefault();
            submitBarText();
          }}
          className="border-border bg-sidebar flex h-[36px] shrink-0 items-center gap-1.5 border-t px-2.5"
        >
          <input
            type="text"
            value={textInput}
            onChange={(e) => setTextInput(e.target.value)}
            placeholder={t("sidePanel.androidTextPlaceholder")}
            className="border-border bg-canvas text-foreground placeholder:text-muted-foreground h-[24px] min-w-0 flex-1 rounded-md border px-2 text-[11.5px] outline-none focus:border-foreground/20"
          />
          <button
            type="button"
            disabled={!textInput}
            onClick={submitBarText}
            className="text-foreground hover:bg-accent inline-flex h-[24px] shrink-0 cursor-pointer items-center rounded-md px-2 text-[11.5px] font-medium transition-colors disabled:cursor-default disabled:opacity-35"
          >
            {t("sidePanel.sendText")}
          </button>
          <button
            type="button"
            title="Enter"
            onClick={() => {
              flushBufferedText();
              void enqueueAction({ kind: "press_key", key: "ENTER" });
            }}
            className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[24px] w-[24px] shrink-0 cursor-pointer items-center justify-center rounded-md transition-colors"
          >
            <CornerDownLeft className="h-[13px] w-[13px]" />
          </button>
        </form>
      )}
    </div>
  );
});
