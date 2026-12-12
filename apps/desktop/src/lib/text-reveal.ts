import { useEffect, useMemo, useRef, useState } from "react";
import type { InlineSpanView, RichBlockView } from "@/lib/orbit-ipc";

const TEXT_REVEAL_HORIZON_MS = 150;
const FRAME_INTERVAL_MS = 1000 / 60;
const MAX_ELAPSED_MS = 240;

const graphemeSegmenter =
  typeof Intl !== "undefined" && typeof Intl.Segmenter === "function"
    ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
    : null;

function clampToSafeGraphemeBoundary(text: string, index: number): number {
  if (index <= 0) return 0;
  if (index >= text.length) return text.length;
  const prevCode = text.charCodeAt(index - 1);
  const currCode = text.charCodeAt(index);
  // O(1) fast-path for ASCII boundaries (the common case for code and Latin prose).
  if (prevCode < 0x80 && currCode < 0x80) {
    return prevCode === 0x0d && currCode === 0x0a ? index - 1 : index;
  }
  if (graphemeSegmenter) {
    // Segment only a bounded local window around `index` instead of scanning the entire string
    // (critical for large streaming code blocks at 60Hz).
    let winStart = Math.max(0, index - 32);
    if (winStart > 0) {
      const c = text.charCodeAt(winStart);
      if (c >= 0xdc00 && c <= 0xdfff) winStart = Math.max(0, winStart - 1);
    }
    let winEnd = Math.min(text.length, index + 32);
    if (winEnd < text.length) {
      const c = text.charCodeAt(winEnd - 1);
      if (c >= 0xd800 && c <= 0xdbff) winEnd = Math.min(text.length, winEnd + 1);
    }
    const seg = graphemeSegmenter.segment(text.slice(winStart, winEnd)).containing(index - winStart);
    return seg ? winStart + seg.index : index;
  }
  if (prevCode >= 0xd800 && prevCode <= 0xdbff) {
    return Math.max(0, index - 1);
  }
  return index;
}

function countLinesInString(text: string): number {
  let count = 1;
  let idx = text.indexOf("\n");
  while (idx !== -1) {
    count += 1;
    idx = text.indexOf("\n", idx + 1);
  }
  return count;
}

function countSpansLength(spans: InlineSpanView[]): number {
  let len = 0;
  for (const s of spans) len += s.text.length;
  return len;
}

function countTableBlockChars(block: Extract<RichBlockView, { kind: "table" }>): number {
  let total = 0;
  for (const h of block.headers) {
    total += countSpansLength(h.spans);
  }
  for (const r of block.rows) {
    for (const c of r.cells) {
      total += countSpansLength(c.spans);
    }
  }
  return total;
}

export function countRichBlocksChars(blocks: RichBlockView[]): number {
  let total = 0;
  for (const b of blocks) {
    switch (b.kind) {
      case "heading":
      case "paragraph":
      case "list_item":
      case "block_quote":
        total += countSpansLength(b.spans);
        break;
      case "code_block":
        total += b.raw_code.length;
        break;
      case "table":
        total += countTableBlockChars(b);
        break;
      case "math_block":
        total += Math.min(Math.max(b.tex.length, 1), 16);
        break;
      case "media":
        total += Math.max(1, (b.alt?.length ?? 0) + 1);
        break;
      case "horizontal_rule":
        total += 1;
        break;
    }
  }
  return total;
}

function sliceSpans(spans: InlineSpanView[], budget: number): InlineSpanView[] {
  if (budget <= 0) return [];
  const out: InlineSpanView[] = [];
  let rem = budget;
  for (const span of spans) {
    if (rem <= 0) break;
    if (span.math_ml) {
      out.push(span);
      rem = Math.max(0, rem - span.text.length);
      continue;
    }
    if (span.text.length <= rem) {
      out.push(span);
      rem -= span.text.length;
    } else {
      const cut = clampToSafeGraphemeBoundary(span.text, rem);
      if (cut > 0) {
        out.push({ ...span, text: span.text.slice(0, cut) });
      }
      rem = 0;
    }
  }
  return out;
}

export function sliceRichBlocks(blocks: RichBlockView[], budget: number): RichBlockView[] {
  const total = countRichBlocksChars(blocks);
  if (budget >= total) return blocks;
  if (budget <= 0) return [];

  const out: RichBlockView[] = [];
  let rem = budget;

  for (const block of blocks) {
    if (rem <= 0) break;
    switch (block.kind) {
      case "heading":
      case "paragraph":
      case "list_item":
      case "block_quote": {
        const len = countSpansLength(block.spans);
        if (len <= rem) {
          out.push(block);
          rem -= len;
        } else {
          const sliced = sliceSpans(block.spans, rem);
          if (sliced.length > 0) {
            out.push({ ...block, spans: sliced });
          }
          rem = 0;
        }
        break;
      }
      case "code_block": {
        const len = block.raw_code.length;
        if (len <= rem) {
          out.push(block);
          rem -= len;
        } else {
          const cut = clampToSafeGraphemeBoundary(block.raw_code, rem);
          const partialCode = block.raw_code.slice(0, cut);
          const lineCount = countLinesInString(partialCode);
          out.push({
            ...block,
            raw_code: partialCode,
            lines: block.lines.slice(0, lineCount),
          });
          rem = 0;
        }
        break;
      }
      case "table": {
        const tableLen = countTableBlockChars(block);
        if (tableLen <= rem) {
          out.push(block);
          rem -= tableLen;
          break;
        }
        const nextHeaders = block.headers.map((h) => {
          if (rem <= 0) return { spans: [] };
          const len = countSpansLength(h.spans);
          if (len <= rem) {
            rem -= len;
            return h;
          }
          const sliced = sliceSpans(h.spans, rem);
          rem = 0;
          return { spans: sliced };
        });
        const nextRows = [];
        for (const row of block.rows) {
          if (rem <= 0) break;
          const nextCells = row.cells.map((c) => {
            if (rem <= 0) return { spans: [] };
            const len = countSpansLength(c.spans);
            if (len <= rem) {
              rem -= len;
              return c;
            }
            const sliced = sliceSpans(c.spans, rem);
            rem = 0;
            return { spans: sliced };
          });
          nextRows.push({ cells: nextCells });
        }
        out.push({
          ...block,
          headers: nextHeaders,
          rows: nextRows,
        });
        break;
      }
      case "math_block": {
        const cost = Math.min(Math.max(block.tex.length, 1), 16);
        out.push(block);
        rem = Math.max(0, rem - cost);
        break;
      }
      case "media": {
        out.push(block);
        rem = Math.max(0, rem - Math.max(1, (block.alt?.length ?? 0) + 1));
        break;
      }
      case "horizontal_rule":
        out.push(block);
        rem -= 1;
        break;
    }
  }

  return out;
}

export function prefersReducedMotion(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false;
  }
  return Boolean(window.matchMedia("(prefers-reduced-motion: reduce)")?.matches);
}

export function isDocumentHidden(): boolean {
  return typeof document !== "undefined" && Boolean(document.hidden);
}

export function shouldPaceTextReveal(streaming: boolean): boolean {
  if (!streaming) return false;
  if (typeof window === "undefined" || typeof window.requestAnimationFrame !== "function") {
    return false;
  }
  if (prefersReducedMotion() || isDocumentHidden()) {
    return false;
  }
  return true;
}

/**
 * Paces lumpy network/daemon streaming deltas over a smooth 150ms 60Hz horizon
 * while rendering historical or already-completed messages 100% immediately on first paint.
 * Short-circuits immediately under `prefers-reduced-motion: reduce` or hidden tabs with zero rAF CPU.
 * Optional `resetKey` resets revealed progress when advancing to a newly streamed tail block.
 */
export function usePacedRichBlocks(
  blocks: RichBlockView[],
  streaming = false,
  resetKey?: string | number,
): RichBlockView[] {
  const targetChars = useMemo(() => countRichBlocksChars(blocks), [blocks]);
  const [revealedChars, setRevealedChars] = useState<number>(() => targetChars);
  const targetRef = useRef<number>(targetChars);
  const revealedRef = useRef<number>(revealedChars);
  const prevResetKeyRef = useRef<string | number | undefined>(resetKey);
  const rafIdRef = useRef<number>(0);
  const prevFrameMsRef = useRef<number | null>(null);

  targetRef.current = targetChars;
  const pacingEnabled = shouldPaceTextReveal(streaming);

  useEffect(() => {
    const keyChanged = prevResetKeyRef.current !== resetKey;
    prevResetKeyRef.current = resetKey;

    if (!pacingEnabled) {
      if (rafIdRef.current !== 0 && typeof window !== "undefined") {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = 0;
      }
      prevFrameMsRef.current = null;
      revealedRef.current = targetChars;
      setRevealedChars((prev) => (prev === targetChars ? prev : targetChars));
      return;
    }

    if (keyChanged && resetKey !== undefined) {
      revealedRef.current = 0;
      setRevealedChars(0);
    } else if (targetChars < revealedRef.current) {
      revealedRef.current = targetChars;
      setRevealedChars(targetChars);
    }

    if (revealedRef.current >= targetChars || rafIdRef.current !== 0) {
      return;
    }

    prevFrameMsRef.current = null;

    const stepFrame = (nowMs: number) => {
      if (prefersReducedMotion() || isDocumentHidden()) {
        rafIdRef.current = 0;
        prevFrameMsRef.current = null;
        const target = targetRef.current;
        revealedRef.current = target;
        setRevealedChars((prev) => (prev === target ? prev : target));
        return;
      }

      const prevMs = prevFrameMsRef.current;
      const elapsed =
        prevMs === null ? FRAME_INTERVAL_MS : Math.min(MAX_ELAPSED_MS, nowMs - prevMs);

      if (elapsed >= FRAME_INTERVAL_MS * 0.85) {
        prevFrameMsRef.current = nowMs;
        const cur = revealedRef.current;
        const target = targetRef.current;
        const backlog = target - cur;
        if (backlog > 0) {
          const delta = Math.max(1, Math.ceil((backlog * elapsed) / TEXT_REVEAL_HORIZON_MS));
          const next = Math.min(target, cur + delta);
          revealedRef.current = next;
          setRevealedChars(next);
        }
      }

      if (revealedRef.current < targetRef.current) {
        rafIdRef.current = window.requestAnimationFrame(stepFrame);
      } else {
        rafIdRef.current = 0;
        prevFrameMsRef.current = null;
      }
    };

    rafIdRef.current = window.requestAnimationFrame(stepFrame);
  }, [pacingEnabled, targetChars, resetKey]);

  useEffect(() => {
    if (!streaming) return;

    const catchUpAndPause = () => {
      if (rafIdRef.current !== 0 && typeof window !== "undefined") {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = 0;
      }
      prevFrameMsRef.current = null;
      const target = targetRef.current;
      revealedRef.current = target;
      setRevealedChars((prev) => (prev === target ? prev : target));
    };

    const onVisibilityChange = () => {
      if (isDocumentHidden()) {
        catchUpAndPause();
      }
    };

    const onReducedMotionChange = () => {
      if (prefersReducedMotion()) {
        catchUpAndPause();
      }
    };

    const hasDoc = typeof document !== "undefined";
    if (hasDoc) {
      document.addEventListener("visibilitychange", onVisibilityChange);
    }

    const mql =
      typeof window !== "undefined" && typeof window.matchMedia === "function"
        ? window.matchMedia("(prefers-reduced-motion: reduce)")
        : null;
    mql?.addEventListener?.("change", onReducedMotionChange);

    return () => {
      if (hasDoc) {
        document.removeEventListener("visibilitychange", onVisibilityChange);
      }
      mql?.removeEventListener?.("change", onReducedMotionChange);
    };
  }, [streaming]);

  useEffect(() => {
    return () => {
      if (rafIdRef.current !== 0 && typeof window !== "undefined") {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = 0;
      }
    };
  }, []);

  return useMemo(
    () =>
      pacingEnabled && revealedChars < targetChars
        ? sliceRichBlocks(blocks, revealedChars)
        : blocks,
    [blocks, pacingEnabled, revealedChars, targetChars],
  );
}
