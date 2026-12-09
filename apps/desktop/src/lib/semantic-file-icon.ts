import {
  Database,
  File,
  FileCode2,
  FileCog,
  FileImage,
  FileJson2,
  FileLock2,
  FileTerminal,
  FileText,
  Film,
  Music,
  type LucideIcon,
} from "lucide-react";

const LOCKFILE_NAMES = new Set([
  "cargo.lock",
  "package-lock.json",
  "pnpm-lock.yaml",
  "yarn.lock",
  "bun.lock",
  "bun.lockb",
  "flake.lock",
  "poetry.lock",
  "uv.lock",
]);

const CODE_EXTENSIONS = new Set([
  "rs",
  "ts",
  "tsx",
  "js",
  "jsx",
  "mjs",
  "cjs",
  "py",
  "go",
  "swift",
  "kt",
  "kts",
  "java",
  "c",
  "h",
  "cc",
  "cpp",
  "hpp",
  "cs",
  "rb",
  "php",
  "lua",
  "zig",
  "nix",
  "proto",
  "graphql",
  "gql",
  "css",
  "scss",
  "less",
  "html",
  "vue",
  "svelte",
  "astro",
]);

/** Resolves a semantic monochrome Lucide icon from a filename or extension. */
export function resolveSemanticFileIcon(basename: string): LucideIcon {
  const lower = basename.toLowerCase();

  if (LOCKFILE_NAMES.has(lower) || lower.endsWith(".lock")) {
    return FileLock2;
  }
  if (
    lower === "dockerfile" ||
    lower.startsWith("dockerfile.") ||
    lower.startsWith(".env") ||
    lower.includes(".config.")
  ) {
    return FileCog;
  }
  if (lower === "makefile" || lower === "justfile") {
    return FileTerminal;
  }
  if (lower === "license" || lower.startsWith("readme") || lower.startsWith("changelog")) {
    return FileText;
  }

  const dotIdx = lower.lastIndexOf(".");
  const ext = dotIdx >= 0 ? lower.slice(dotIdx + 1) : "";

  switch (ext) {
    case "json":
    case "jsonc":
    case "jsonl":
      return FileJson2;
    case "toml":
    case "yaml":
    case "yml":
    case "ini":
    case "conf":
    case "plist":
      return FileCog;
    case "sh":
    case "zsh":
    case "bash":
    case "fish":
    case "ps1":
      return FileTerminal;
    case "md":
    case "mdx":
    case "txt":
    case "rst":
    case "adoc":
    case "pdf":
      return FileText;
    case "mp4":
    case "mov":
    case "m4v":
    case "webm":
    case "mkv":
      return Film;
    case "mp3":
    case "wav":
    case "m4a":
    case "aac":
    case "ogg":
    case "flac":
    case "opus":
    case "weba":
      return Music;
    case "png":
    case "jpg":
    case "jpeg":
    case "webp":
    case "gif":
    case "svg":
    case "ico":
    case "icns":
    case "bmp":
      return FileImage;
    case "sql":
    case "sqlite":
    case "db":
    case "prisma":
      return Database;
    default:
      return CODE_EXTENSIONS.has(ext) ? FileCode2 : File;
  }
}
