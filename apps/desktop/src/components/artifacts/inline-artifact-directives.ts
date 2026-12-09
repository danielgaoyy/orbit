export interface ParsedInlineArtifactDirective {
  id?: string;
  title?: string;
  resourceUri?: string;
  index: number;
}

/**
 * Strip CommonMark fenced code blocks (`` ``` `` / `~~~`) and inline backtick code spans
 * so documentation examples containing `<orbit-artifact>` / `<agent-embed>` are ignored.
 */
function stripMarkdownCodeRegions(text: string): string {
  const lines = text.split(/(?<=\n)/);
  const kept: string[] = [];
  let fenceChar = "";
  let fenceLen = 0;

  for (const line of lines) {
    const trimmed = line.trimStart();
    if (fenceChar) {
      let run = 0;
      while (run < trimmed.length && trimmed[run] === fenceChar) run += 1;
      if (run >= fenceLen && trimmed.slice(run).trim().length === 0) {
        fenceChar = "";
        fenceLen = 0;
      }
      kept.push(" ".repeat(line.length));
      continue;
    }
    const ch = trimmed[0];
    if (ch === "`" || ch === "~") {
      let run = 0;
      while (run < trimmed.length && trimmed[run] === ch) run += 1;
      const info = trimmed.slice(run);
      // CommonMark: backtick fence info strings cannot contain backticks
      if (run >= 3 && !(ch === "`" && info.includes("`"))) {
        fenceChar = ch;
        fenceLen = run;
        kept.push(" ".repeat(line.length));
        continue;
      }
    }
    kept.push(line);
  }

  const withoutFences = kept.join("");
  // Mask inline backtick spans with spaces while preserving indices
  let out = "";
  let i = 0;
  while (i < withoutFences.length) {
    if (withoutFences[i] !== "`") {
      out += withoutFences[i];
      i += 1;
      continue;
    }
    const openStart = i;
    while (i < withoutFences.length && withoutFences[i] === "`") i += 1;
    const tickLen = i - openStart;
    let scan = i;
    let closeEnd = -1;
    while (scan < withoutFences.length) {
      if (withoutFences[scan] === "`") {
        const runStart = scan;
        while (scan < withoutFences.length && withoutFences[scan] === "`") scan += 1;
        if (scan - runStart === tickLen) {
          closeEnd = scan;
          break;
        }
      } else {
        scan += 1;
      }
    }
    if (closeEnd !== -1) {
      out += " ".repeat(closeEnd - openStart);
      i = closeEnd;
    } else {
      out += withoutFences.slice(openStart, i);
    }
  }
  return out;
}

function findQuotedTagEnd(text: string, start: number, maxLen = 4096): number {
  let quote: string | null = null;
  const end = Math.min(text.length, start + maxLen);
  for (let i = start; i < end; i += 1) {
    const ch = text[i];
    if (quote) {
      if (ch === quote) quote = null;
    } else if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (ch === ">") {
      return i;
    }
  }
  return -1;
}

function parseDirectiveAttributes(rawAttrs: string): Record<string, string> {
  const attrs: Record<string, string> = {};
  let i = 0;
  const n = rawAttrs.length;
  while (i < n) {
    while (i < n && /\s/.test(rawAttrs[i])) i += 1;
    if (i >= n) break;
    const keyStart = i;
    while (i < n && !/\s/.test(rawAttrs[i]) && rawAttrs[i] !== "=" && rawAttrs[i] !== "/") i += 1;
    const key = rawAttrs.slice(keyStart, i).trim().toLowerCase();
    if (!key) {
      i += 1;
      continue;
    }
    while (i < n && /\s/.test(rawAttrs[i])) i += 1;
    if (i >= n || rawAttrs[i] !== "=") {
      attrs[key] = "true";
      continue;
    }
    i += 1;
    while (i < n && /\s/.test(rawAttrs[i])) i += 1;
    if (i >= n) break;
    let val = "";
    if (rawAttrs[i] === '"' || rawAttrs[i] === "'") {
      const q = rawAttrs[i];
      i += 1;
      const valStart = i;
      while (i < n && rawAttrs[i] !== q) i += 1;
      val = rawAttrs.slice(valStart, i);
      if (i < n) i += 1;
    } else {
      const valStart = i;
      while (i < n && !/\s/.test(rawAttrs[i])) i += 1;
      val = rawAttrs.slice(valStart, i);
    }
    attrs[key] = val;
  }
  return attrs;
}

/**
 * Safely scan an assistant message for `<orbit-artifact>` / `<agent-embed>` directives
 * while ignoring fenced code blocks & inline code spans and handling `>` inside quoted attributes.
 */
export function extractInlineArtifactDirectives(text: string): ParsedInlineArtifactDirective[] {
  const lowerRaw = text.toLowerCase();
  if (!lowerRaw.includes("<orbit-artifact") && !lowerRaw.includes("<agent-embed")) {
    return [];
  }

  const scrubbed = stripMarkdownCodeRegions(text);
  const lower = scrubbed.toLowerCase();
  const out: ParsedInlineArtifactDirective[] = [];
  const tags = ["orbit-artifact", "agent-embed"] as const;
  let cursor = 0;

  while (cursor < lower.length && out.length < 16) {
    let bestIdx = -1;
    let bestTag = "";
    for (const tag of tags) {
      const needle = `<${tag}`;
      let from = cursor;
      while (true) {
        const idx = lower.indexOf(needle, from);
        if (idx === -1) break;
        const after = lower[idx + needle.length];
        if (after === undefined || /\s/.test(after) || after === ">" || after === "/") {
          if (bestIdx === -1 || idx < bestIdx) {
            bestIdx = idx;
            bestTag = tag;
          }
          break;
        }
        from = idx + needle.length;
      }
    }
    if (bestIdx === -1) break;

    const attrStart = bestIdx + 1 + bestTag.length;
    const tagEnd = findQuotedTagEnd(scrubbed, attrStart);
    if (tagEnd === -1) {
      cursor = attrStart;
      continue;
    }

    const attrs = parseDirectiveAttributes(scrubbed.slice(attrStart, tagEnd));
    out.push({
      id: (attrs.id || attrs.artifact_id || "").trim() || undefined,
      title: (attrs.title || attrs.name || "").trim() || undefined,
      resourceUri: (attrs.resource_uri || attrs.resourceuri || attrs.uri || attrs.src || "").trim() || undefined,
      index: bestIdx,
    });
    cursor = tagEnd + 1;
  }

  return out;
}
