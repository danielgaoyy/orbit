#!/usr/bin/env node
/**
 * Verify all 18 release version files stay strictly synchronized across Rust,
 * Tauri Desktop, Docs, Android, HarmonyOS, iOS, and native macOS — including the integer
 * versionCode / CURRENT_PROJECT_VERSION formula (MAJOR*1_000_000 + MINOR*1000 + PATCH).
 *
 * Usage:
 *   node scripts/check-version-sync.mjs
 *   node scripts/check-version-sync.mjs --tag v0.15.8
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");

function parseArgs(argv) {
  let expectedTag = null;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--tag") {
      expectedTag = argv[i + 1] ?? "";
      i += 1;
    } else if (arg.startsWith("--tag=")) {
      expectedTag = arg.slice("--tag=".length);
    } else {
      console.error(`[check-version-sync] Unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  return { expectedTag };
}

function read(rel) {
  return fs.readFileSync(path.join(ROOT, rel), "utf8");
}

function computeVersionCode(semver) {
  const m = /^(\d+)\.(\d+)\.(\d+)$/.exec(semver);
  if (!m) {
    throw new Error(`Invalid X.Y.Z semver: ${semver}`);
  }
  const major = Number(m[1]);
  const minor = Number(m[2]);
  const patch = Number(m[3]);
  return major * 1_000_000 + minor * 1_000 + patch;
}

function extractCargoLockVersion(content, pkgName) {
  const re = new RegExp(
    `\\[\\[package\\]\\]\\r?\\nname = "${pkgName}"\\r?\\nversion = "([^"]+)"`,
  );
  const m = re.exec(content);
  return m ? m[1] : null;
}

const { expectedTag } = parseArgs(process.argv.slice(2));
const errors = [];

const rootCargo = read("Cargo.toml");
const wsMatch = /\[workspace\.package\][\s\S]*?^version\s*=\s*"([^"]+)"/m.exec(
  rootCargo,
);
if (!wsMatch) {
  console.error("[check-version-sync] Failed to parse [workspace.package].version in Cargo.toml");
  process.exit(1);
}
const canonicalVersion = wsMatch[1];
let expectedCode;
try {
  expectedCode = computeVersionCode(canonicalVersion);
} catch (err) {
  console.error(`[check-version-sync] ${err.message}`);
  process.exit(1);
}

function checkEqual(label, actual, expected) {
  if (actual !== expected) {
    errors.push(`${label}: expected ${JSON.stringify(expected)}, found ${JSON.stringify(actual)}`);
  }
}

if (expectedTag !== null) {
  const normalizedTag = expectedTag.replace(/^refs\/tags\//, "").replace(/^v/, "");
  checkEqual(`Git tag (${expectedTag})`, normalizedTag, canonicalVersion);
}

// 1. Root Cargo.lock (orbit-cli)
checkEqual(
  "Cargo.lock (orbit-cli)",
  extractCargoLockVersion(read("Cargo.lock"), "orbit-cli"),
  canonicalVersion,
);

// 2. apps/desktop/package.json & package-lock.json
const desktopPkg = JSON.parse(read("apps/desktop/package.json"));
checkEqual("apps/desktop/package.json version", desktopPkg.version, canonicalVersion);
const desktopLock = JSON.parse(read("apps/desktop/package-lock.json"));
checkEqual("apps/desktop/package-lock.json version", desktopLock.version, canonicalVersion);
checkEqual(
  'apps/desktop/package-lock.json packages[""].version',
  desktopLock.packages?.[""]?.version ?? null,
  canonicalVersion,
);

// 3. apps/docs/package.json, package-lock.json & landing-copy.ts
const docsPkg = JSON.parse(read("apps/docs/package.json"));
checkEqual("apps/docs/package.json version", docsPkg.version, canonicalVersion);
const docsLock = JSON.parse(read("apps/docs/package-lock.json"));
checkEqual("apps/docs/package-lock.json version", docsLock.version, canonicalVersion);
checkEqual(
  'apps/docs/package-lock.json packages[""].version',
  docsLock.packages?.[""]?.version ?? null,
  canonicalVersion,
);
const landingCopy = read("apps/docs/src/data/landing-copy.ts");
const landingVerMatch = /^export const ORBIT_VERSION = "([^"]+)";$/m.exec(landingCopy);
const landingShortMatch = /^export const ORBIT_VERSION_SHORT = "([^"]+)";$/m.exec(landingCopy);
const [canonMajor, canonMinor] = canonicalVersion.split(".");
checkEqual(
  "apps/docs/src/data/landing-copy.ts ORBIT_VERSION",
  landingVerMatch ? landingVerMatch[1] : null,
  `v${canonicalVersion}`,
);
checkEqual(
  "apps/docs/src/data/landing-copy.ts ORBIT_VERSION_SHORT",
  landingShortMatch ? landingShortMatch[1] : null,
  `v${canonMajor}.${canonMinor}`,
);

// 4. apps/desktop/src-tauri/Cargo.toml, Cargo.lock & tauri.conf.json
const tauriCargo = read("apps/desktop/src-tauri/Cargo.toml");
const tauriCargoMatch = /\[package\][\s\S]*?^version\s*=\s*"([^"]+)"/m.exec(tauriCargo);
checkEqual(
  "apps/desktop/src-tauri/Cargo.toml version",
  tauriCargoMatch ? tauriCargoMatch[1] : null,
  canonicalVersion,
);
checkEqual(
  "apps/desktop/src-tauri/Cargo.lock (orbit-desktop)",
  extractCargoLockVersion(read("apps/desktop/src-tauri/Cargo.lock"), "orbit-desktop"),
  canonicalVersion,
);
const tauriConf = JSON.parse(read("apps/desktop/src-tauri/tauri.conf.json"));
checkEqual("apps/desktop/src-tauri/tauri.conf.json version", tauriConf.version, canonicalVersion);

// 5. Desktop TypeScript fallback versions & smoke-render mocks
const generalSection = read("apps/desktop/src/components/settings/general-section.tsx");
const generalMatch = /normalizeSemver\(storeAppVersion\)\s*\?\?\s*"([^"]+)"/.exec(generalSection);
checkEqual(
  "apps/desktop/src/components/settings/general-section.tsx fallback",
  generalMatch ? generalMatch[1] : null,
  canonicalVersion,
);

const ipcClient = read("apps/desktop/src/lib/ipc/client.ts");
const ipcMatch = /invokeOrFallback\(\s*"get_app_version"\s*,\s*"([^"]+)"\s*\)/.exec(ipcClient);
checkEqual(
  "apps/desktop/src/lib/ipc/client.ts getAppVersion fallback",
  ipcMatch ? ipcMatch[1] : null,
  canonicalVersion,
);

const smokeRender = read("apps/desktop/scripts/smoke-render.mjs");
const smokeDaemonMatch = /daemon_version:\s*"([^"]+)"/.exec(smokeRender);
const smokeCoreMatch = /core_version:\s*"([^"]+)"/.exec(smokeRender);
const smokeAppMatch = /case\s+"get_app_version":\s*\r?\n\s*return\s+"([^"]+)"/.exec(smokeRender);
checkEqual(
  "apps/desktop/scripts/smoke-render.mjs daemon_version",
  smokeDaemonMatch ? smokeDaemonMatch[1] : null,
  canonicalVersion,
);
checkEqual(
  "apps/desktop/scripts/smoke-render.mjs core_version",
  smokeCoreMatch ? smokeCoreMatch[1] : null,
  canonicalVersion,
);
checkEqual(
  "apps/desktop/scripts/smoke-render.mjs get_app_version",
  smokeAppMatch ? smokeAppMatch[1] : null,
  canonicalVersion,
);

// 6. Android build.gradle.kts
const androidGradle = read("apps/android/app/build.gradle.kts");
const androidCodeMatch = /^\s*versionCode\s*=\s*(\d+)/m.exec(androidGradle);
const androidNameMatch = /^\s*versionName\s*=\s*"([^"]+)"/m.exec(androidGradle);
checkEqual(
  "apps/android/app/build.gradle.kts versionCode",
  androidCodeMatch ? Number(androidCodeMatch[1]) : null,
  expectedCode,
);
checkEqual(
  "apps/android/app/build.gradle.kts versionName",
  androidNameMatch ? androidNameMatch[1] : null,
  canonicalVersion,
);

// 7. HarmonyOS AppScope/app.json5
const harmonyApp = read("apps/harmony/AppScope/app.json5");
const harmonyCodeMatch = /"versionCode"\s*:\s*(\d+)/.exec(harmonyApp);
const harmonyNameMatch = /"versionName"\s*:\s*"([^"]+)"/.exec(harmonyApp);
checkEqual(
  "apps/harmony/AppScope/app.json5 versionCode",
  harmonyCodeMatch ? Number(harmonyCodeMatch[1]) : null,
  expectedCode,
);
checkEqual(
  "apps/harmony/AppScope/app.json5 versionName",
  harmonyNameMatch ? harmonyNameMatch[1] : null,
  canonicalVersion,
);

// 8. iOS project.yml & OrbitIosStore.swift fallback
const iosProj = read("apps/ios/project.yml");
const iosMarketingMatch = /^\s*MARKETING_VERSION:\s*"([^"]+)"/m.exec(iosProj);
const iosBuildMatch = /^\s*CURRENT_PROJECT_VERSION:\s*"(\d+)"/m.exec(iosProj);
checkEqual(
  "apps/ios/project.yml MARKETING_VERSION",
  iosMarketingMatch ? iosMarketingMatch[1] : null,
  canonicalVersion,
);
checkEqual(
  "apps/ios/project.yml CURRENT_PROJECT_VERSION",
  iosBuildMatch ? Number(iosBuildMatch[1]) : null,
  expectedCode,
);

const iosStore = read("apps/ios/Sources/Store/OrbitIosStore.swift");
const iosStoreMatch =
  /Bundle\.main\.infoDictionary\?\["CFBundleShortVersionString"\]\s+as\?\s+String\s+\?\?\s+"([^"]+)"/.exec(
    iosStore,
  );
checkEqual(
  "apps/ios/Sources/Store/OrbitIosStore.swift appShortVersion fallback",
  iosStoreMatch ? iosStoreMatch[1] : null,
  canonicalVersion,
);

// 9. Native macOS project.yml
const macosProj = read("apps/macos/project.yml");
const macosMarketingMatch = /^\s*MARKETING_VERSION:\s*"([^"]+)"/m.exec(macosProj);
const macosBuildMatch = /^\s*CURRENT_PROJECT_VERSION:\s*"(\d+)"/m.exec(macosProj);
checkEqual(
  "apps/macos/project.yml MARKETING_VERSION",
  macosMarketingMatch ? macosMarketingMatch[1] : null,
  canonicalVersion,
);
checkEqual(
  "apps/macos/project.yml CURRENT_PROJECT_VERSION",
  macosBuildMatch ? Number(macosBuildMatch[1]) : null,
  expectedCode,
);

if (errors.length > 0) {
  console.error(
    `[check-version-sync] FAILED (${errors.length} mismatch(es) against v${canonicalVersion} / code ${expectedCode}):`,
  );
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  console.error("Run `node scripts/bump-version.mjs <X.Y.Z>` to synchronize all 18 release files.");
  process.exit(1);
}

console.log(
  `[check-version-sync] PASS: all 18 release files aligned at v${canonicalVersion} (code ${expectedCode})${expectedTag ? ` matching tag ${expectedTag}` : ""}.`,
);
