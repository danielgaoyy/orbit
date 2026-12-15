export function slashPath(value: string) {
  return value.replace(/\\/g, "/").replace(/^\/\/\?\/UNC\//i, "//").replace(/^\/\/\?\/(?=[a-z]:\/)/i, "");
}

export function isAbsoluteHostPath(value: string) {
  return /^(?:\/|[a-z]:\/)/i.test(slashPath(value));
}

export function hostPathKey(value: string, cwd = value) {
  const path = slashPath(value);
  return /^(?:[a-z]:\/|\/\/)/i.test(slashPath(cwd)) ? path.toLowerCase() : path;
}

export function normalizeHostPath(value: string) {
  const path = slashPath(value);
  const root = /^(?:\/\/[^/]+\/[^/]+\/?|[a-z]:\/|\/|~\/)/i.exec(path)?.[0] ?? "";
  const parts: string[] = [];
  for (const part of path.slice(root.length).split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") {
      if (parts.length && parts.at(-1) !== "..") parts.pop();
      else if (!root) parts.push(part);
    } else parts.push(part);
  }
  return root + parts.join("/");
}

export function workspaceEntryPath(value: string) {
  if (isAbsoluteHostPath(value.trimStart()) || /^[a-z]:/i.test(value.trimStart())) return null;
  const path = slashPath(value).replace(/\/+$/, "");
  return path.split("/").includes("..") ? null : path;
}
