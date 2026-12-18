#!/usr/bin/env node
/**
 * Atomically bump all 17 Orbit release version files (and lockfiles) to X.Y.Z,
 * then verify via `scripts/check-version-sync.mjs`.
 *
 * Usage:
 *   node scripts/bump-version.mjs 0.15.8
 *   node scripts/bump-version.mjs 0.15.8 --skip-lockfiles
 */

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");

const args = process.argv.slice(2);
const nextVersion = args.find((a) => !a.startsWith("--"));
const skipLockfiles = args.includes("--skip-lockfiles");

if (!nextVersion || !/^\d+\.\d+\.\d+$/.test(nextVersion)) {
  console.error("Usage: node scripts/bump-version.mjs <X.Y.Z> [--skip-lockfiles]");
  process.exit(2);
}

const [major, minor, patch] = nextVersion.split(".").map(Number);
const nextCode = major * 1_000_000 + minor * 1_000 + patch;

function replaceOne(rel, regex, replacement) {
  const full = path.join(ROOT, rel);
  const before = fs.readFileSync(full, "utf8");
  if (!regex.test(before)) {
    throw new Error(`Pattern ${regex} did not match in ${rel}`);
  }
  const after = before.replace(regex, replacement);
  fs.writeFileSync(full, after, "utf8");
}

function updateJsonVersion(rel, isPackageLock = false) {
  const full = path.join(ROOT, rel);
  const raw = fs.readFileSync(full, "utf8");
  const parsed = JSON.parse(raw);
  parsed.version = nextVersion;
  if (isPackageLock && parsed.packages?.[""]) {
    parsed.packages[""].version = nextVersion;
  }
  fs.writeFileSync(full, `${JSON.stringify(parsed, null, 2)}\n`, "utf8");
}

// 1. Cargo.toml
replaceOne(
  "Cargo.toml",
  /(\[workspace\.package\][\s\S]*?^version\s*=\s*")[^"]+(")/m,
  `$1${nextVersion}$2`,
);

// 2. apps/desktop & apps/docs package.json (+ landing-copy.ts)
updateJsonVersion("apps/desktop/package.json", false);
updateJsonVersion("apps/docs/package.json", false);
replaceOne(
  "apps/docs/src/data/landing-copy.ts",
  /^(export const ORBIT_VERSION = ")v[^"]+(";)$/m,
  `$1v${nextVersion}$2`,
);
replaceOne(
  "apps/docs/src/data/landing-copy.ts",
  /^(export const ORBIT_VERSION_SHORT = ")v[^"]+(";)$/m,
  `$1v${major}.${minor}$2`,
);

// 3. Tauri Cargo.toml & tauri.conf.json
replaceOne(
  "apps/desktop/src-tauri/Cargo.toml",
  /(\[package\][\s\S]*?^version\s*=\s*")[^"]+(")/m,
  `$1${nextVersion}$2`,
);
updateJsonVersion("apps/desktop/src-tauri/tauri.conf.json", false);

// 4. Desktop TS fallbacks & smoke-render mocks
replaceOne(
  "apps/desktop/src/components/settings/general-section.tsx",
  /(normalizeSemver\(storeAppVersion\)\s*\?\?\s*")[^"]+(")/,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/desktop/src/lib/ipc/client.ts",
  /(invokeOrFallback\(\s*"get_app_version"\s*,\s*")[^"]+("\s*\))/,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/desktop/scripts/smoke-render.mjs",
  /(daemon_version:\s*")[^"]+(")/,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/desktop/scripts/smoke-render.mjs",
  /(core_version:\s*")[^"]+(")/,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/desktop/scripts/smoke-render.mjs",
  /(case\s+"get_app_version":\s*\r?\n\s*return\s+")[^"]+(")/,
  `$1${nextVersion}$2`,
);

// 5. Android
replaceOne(
  "apps/android/app/build.gradle.kts",
  /^(\s*versionCode\s*=\s*)\d+/m,
  `$1${nextCode}`,
);
replaceOne(
  "apps/android/app/build.gradle.kts",
  /^(\s*versionName\s*=\s*")[^"]+(")/m,
  `$1${nextVersion}$2`,
);

// 6. HarmonyOS
replaceOne(
  "apps/harmony/AppScope/app.json5",
  /("versionCode"\s*:\s*)\d+/,
  `$1${nextCode}`,
);
replaceOne(
  "apps/harmony/AppScope/app.json5",
  /("versionName"\s*:\s*")[^"]+(")/,
  `$1${nextVersion}$2`,
);

// 7. iOS
replaceOne(
  "apps/ios/project.yml",
  /^(\s*MARKETING_VERSION:\s*")[^"]+(")/m,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/ios/project.yml",
  /^(\s*CURRENT_PROJECT_VERSION:\s*")\d+(")/m,
  `$1${nextCode}$2`,
);
replaceOne(
  "apps/ios/Sources/Store/OrbitIosStore.swift",
  /(Bundle\.main\.infoDictionary\?\["CFBundleShortVersionString"\]\s+as\?\s+String\s+\?\?\s+")[^"]+(")/,
  `$1${nextVersion}$2`,
);

// 8. Native macOS
replaceOne(
  "apps/macos/project.yml",
  /^(\s*MARKETING_VERSION:\s*")[^"]+(")/m,
  `$1${nextVersion}$2`,
);
replaceOne(
  "apps/macos/project.yml",
  /^(\s*CURRENT_PROJECT_VERSION:\s*")\d+(")/m,
  `$1${nextCode}$2`,
);

if (!skipLockfiles) {
  console.log("[bump-version] Refreshing npm package-lock.json files...");
  updateJsonVersion("apps/desktop/package-lock.json", true);
  updateJsonVersion("apps/docs/package-lock.json", true);

  console.log("[bump-version] Refreshing Cargo.lock files via `cargo metadata`...");
  execFileSync("cargo", ["metadata", "--format-version", "1"], {
    cwd: ROOT,
    stdio: "ignore",
  });
  execFileSync(
    "cargo",
    ["metadata", "--manifest-path", "apps/desktop/src-tauri/Cargo.toml", "--format-version", "1"],
    {
      cwd: ROOT,
      stdio: "ignore",
    },
  );
}

execFileSync(process.execPath, [path.join(__dirname, "check-version-sync.mjs")], {
  cwd: ROOT,
  stdio: "inherit",
});
