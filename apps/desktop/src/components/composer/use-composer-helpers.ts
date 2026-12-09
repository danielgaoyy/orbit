import { useCallback, useEffect, useRef, type RefObject } from "react";

/**
 * Shared Esc-Esc double-tap interrupt handler (420ms window) used across
 * `ConversationComposer` and `AgentStagePane` quick-reply inputs.
 * Returns `true` when the keydown event was handled as an Escape interrupt press.
 */
export function useDoubleEscInterrupt(isBusy: boolean, onInterrupt?: () => void) {
  const lastEscTimeRef = useRef<number>(0);

  return useCallback(
    (e: { key: string; preventDefault: () => void }): boolean => {
      if (e.key !== "Escape" || !isBusy || !onInterrupt) return false;
      const now = Date.now();
      if (now - lastEscTimeRef.current < 420) {
        lastEscTimeRef.current = 0;
        e.preventDefault();
        onInterrupt();
      } else {
        lastEscTimeRef.current = now;
      }
      return true;
    },
    [isBusy, onInterrupt],
  );
}

/**
 * Coalesced `ResizeObserver` width tracker for composer surfaces so wrapping height
 * and compact toolbar thresholds stay synchronized without duplicate observer boilerplate.
 */
export function useElementWidthObserver(
  ref: RefObject<HTMLElement | null>,
  onWidth: (widthPx: number) => void,
  opts?: { box?: ResizeObserverBoxOptions; initialRead?: boolean; depKey?: unknown },
): void {
  const cbRef = useRef(onWidth);
  cbRef.current = onWidth;
  const box = opts?.box;
  const initialRead = opts?.initialRead ?? false;
  const depKey = opts?.depKey;

  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    let lastW = initialRead ? el.clientWidth : 0;
    if (initialRead) cbRef.current(lastW);
    let rafId: number | null = null;
    const ro = new ResizeObserver(([entry]) => {
      const nextW = Math.round(
        box === "border-box"
          ? (entry?.borderBoxSize?.[0]?.inlineSize ?? entry?.contentRect.width ?? 0)
          : (entry?.contentRect.width ?? 0),
      );
      if (nextW <= 0 || nextW === lastW) return;
      lastW = nextW;
      if (rafId !== null) window.cancelAnimationFrame(rafId);
      rafId = window.requestAnimationFrame(() => {
        rafId = null;
        cbRef.current(nextW);
      });
    });
    ro.observe(el, box ? { box } : undefined);
    return () => {
      if (rafId !== null) window.cancelAnimationFrame(rafId);
      ro.disconnect();
    };
  }, [ref, box, initialRead, depKey]);
}
