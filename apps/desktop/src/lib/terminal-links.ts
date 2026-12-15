import { parseOrbitLinkTarget } from "./file-links.ts";

// Quotes may surround just the filename or the entire location.
const candidates = /(?:^|[\s([,])("[^"\n]+"(?::\d+(?::\d+)?)?|'[^'\n]+'(?::\d+(?::\d+)?)?|(?:[a-zA-Z]:[\\/]|\\\\|\/\/)[^:\r\n"'<>]+?:\d+(?::\d+)?|[^\s"'<>()[\],]+?:\d+(?::\d+)?)(?=$|[\s),\]:;.!])/gu;

export function terminalFileLinks(text: string) {
  const results = [];
  for (const match of text.matchAll(candidates)) {
    const label = match[1];
    const path = label.replace(/^(["'])(.*?)\1/, "$2");
    const target = parseOrbitLinkTarget(path);
    if (target?.kind !== "file" || !target.startLine || !/[./\\]/.test(target.rawPath)) continue;
    results.push({ index: match.index + match[0].length - label.length, label, target });
  }
  return results;
}
