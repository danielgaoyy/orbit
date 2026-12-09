import { useMemo } from "react";
import { resolveTypography, type ResolvedTypography } from "@/lib/typography";
import { useOrbitSelector } from "@/state/orbit-store";

/**
 * Shared React hook resolving the active reading, code, and terminal typography metrics
 * from the topic-isolated `"preferences"` slice. Replaces duplicated 8-selector blocks
 * across Stage, Composer, Code Editor, and Terminal panes.
 */
export function useTypography(): ResolvedTypography {
  const conversationFontSize = useOrbitSelector((s) => s.conversationFontSize);
  const codeFontSize = useOrbitSelector((s) => s.codeFontSize);
  const uiFontId = useOrbitSelector((s) => s.uiFontId);
  const contentFontId = useOrbitSelector((s) => s.contentFontId);
  const codeFontId = useOrbitSelector((s) => s.codeFontId);
  const uiFontCustom = useOrbitSelector((s) => s.uiFontCustom);
  const contentFontCustom = useOrbitSelector((s) => s.contentFontCustom);
  const codeFontCustom = useOrbitSelector((s) => s.codeFontCustom);

  return useMemo(
    () =>
      resolveTypography({
        conversationFontSize,
        codeFontSize,
        uiFontId,
        contentFontId,
        codeFontId,
        uiFontCustom,
        contentFontCustom,
        codeFontCustom,
      }),
    [
      conversationFontSize,
      codeFontSize,
      uiFontId,
      contentFontId,
      codeFontId,
      uiFontCustom,
      contentFontCustom,
      codeFontCustom,
    ],
  );
}
