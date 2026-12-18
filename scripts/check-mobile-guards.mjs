#!/usr/bin/env node
// Fast cross-platform mobile architecture & i18n guardrails (runs in <1s):
// 1. Android trilingual strings.xml key parity & printf placeholder parity.
// 2. HarmonyOS red lines:
//    - build-profile.json5 has empty signingConfigs and zero local filesystem paths.
//    - Web(...) only permitted in OrbitWebviewHost.ets and OrbitExternalBrowserOverlay.ets.
//    - crates/orbit-ffi-ohos/src/*.rs files stay <= 600 lines and facade/ has zero napi_ohos imports.
// 3. iOS red lines:
//    - project.yml keeps ITSAppUsesNonExemptEncryption: true.
//    - SwiftUI List row modifiers (.listRow* / .swipeActions) must not sit inside .equatable().

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");

const errors = [];

function walk(dir, predicate, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walk(full, predicate, out);
    } else if (entry.isFile() && predicate(full)) {
      out.push(full);
    }
  }
  return out;
}

// 1. Android trilingual strings.xml parity
function parseAndroidStrings(relPath) {
  const xml = fs.readFileSync(path.join(ROOT, relPath), "utf8");
  const map = new Map();
  const re = /<string\s+[^>]*name="([^"]+)"[^>]*>([\s\S]*?)<\/string>/g;
  let m;
  while ((m = re.exec(xml)) !== null) {
    const key = m[1];
    const val = m[2];
    if (map.has(key)) {
      errors.push(`Duplicate Android string key "${key}" in ${relPath}`);
    }
    map.set(key, val);
  }
  return map;
}

function extractPrintfPlaceholders(text) {
  const matches = text.match(/%(?:(\d+)\$)?[-#+ 0,(]*\d*(?:\.\d+)?[a-zA-Z%]/g) ?? [];
  return matches.filter((token) => token !== "%%").sort();
}

const androidLocales = [
  "apps/android/app/src/main/res/values/strings.xml",
  "apps/android/app/src/main/res/values-zh-rCN/strings.xml",
  "apps/android/app/src/main/res/values-ja/strings.xml",
];
const baseStrings = parseAndroidStrings(androidLocales[0]);
for (const localePath of androidLocales.slice(1)) {
  const locStrings = parseAndroidStrings(localePath);
  for (const key of baseStrings.keys()) {
    if (!locStrings.has(key)) {
      errors.push(`Android i18n missing key "${key}" in ${localePath}`);
      continue;
    }
    const basePh = extractPrintfPlaceholders(baseStrings.get(key));
    const locPh = extractPrintfPlaceholders(locStrings.get(key));
    if (JSON.stringify(basePh) !== JSON.stringify(locPh)) {
      errors.push(
        `Android i18n placeholder mismatch for "${key}" in ${localePath}: expected ${JSON.stringify(basePh)}, got ${JSON.stringify(locPh)}`,
      );
    }
  }
  for (const key of locStrings.keys()) {
    if (!baseStrings.has(key)) {
      errors.push(`Android i18n extra key "${key}" in ${localePath} not in values/strings.xml`);
    }
  }
}

// 2. HarmonyOS red lines
const harmonyBuildProfile = fs.readFileSync(
  path.join(ROOT, "apps/harmony/build-profile.json5"),
  "utf8",
);
if (!/"signingConfigs"\s*:\s*\[\s*\]/.test(harmonyBuildProfile)) {
  errors.push(
    "apps/harmony/build-profile.json5 must keep empty `signingConfigs: []` (never commit local signing configs)",
  );
}
if (/(\/Users\/|\/home\/|[A-Za-z]:\\\\)/.test(harmonyBuildProfile)) {
  errors.push("apps/harmony/build-profile.json5 contains a local absolute filesystem path");
}

const allowedWebFiles = new Set([
  "apps/harmony/entry/src/main/ets/components/stage/OrbitWebviewHost.ets",
  "apps/harmony/entry/src/main/ets/components/shell/OrbitExternalBrowserOverlay.ets",
]);
const etsFiles = walk(
  path.join(ROOT, "apps/harmony/entry/src/main/ets"),
  (p) => p.endsWith(".ets"),
);
if (etsFiles.length === 0) {
  errors.push("HarmonyOS guard scan found 0 .ets files under apps/harmony/entry/src/main/ets");
}
for (const file of etsFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  if (allowedWebFiles.has(rel)) continue;
  const content = fs.readFileSync(file, "utf8");
  if (/\bWeb\s*\(/.test(content)) {
    errors.push(
      `HarmonyOS red line violation: Web() instance found outside sanctioned lightbox/browser hosts in ${rel}`,
    );
  }
}

const ohosRsFiles = walk(
  path.join(ROOT, "crates/orbit-ffi-ohos/src"),
  (p) => p.endsWith(".rs"),
);
if (ohosRsFiles.length === 0) {
  errors.push("HarmonyOS guard scan found 0 .rs files under crates/orbit-ffi-ohos/src");
}
for (const file of ohosRsFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  const content = fs.readFileSync(file, "utf8");
  const lineCount = content.split(/\r?\n/).length;
  if (lineCount > 600) {
    errors.push(`HarmonyOS FFI modularity limit: ${rel} has ${lineCount} lines (max 600)`);
  }
  if (rel.includes("/src/facade/") && /\bnapi_ohos\b/.test(content)) {
    errors.push(`HarmonyOS facade isolation violation: ${rel} references napi_ohos`);
  }
}

// 3. iOS red lines
const iosProject = fs.readFileSync(path.join(ROOT, "apps/ios/project.yml"), "utf8");
if (!/ITSAppUsesNonExemptEncryption:\s*true/.test(iosProject)) {
  errors.push("apps/ios/project.yml must declare ITSAppUsesNonExemptEncryption: true");
}

// Check SwiftUI views do not apply `.equatable()` AFTER `.listRow*` / `.swipeActions` on the same immediate chain
const iosSwiftFiles = walk(
  path.join(ROOT, "apps/ios/Sources"),
  (p) => p.endsWith(".swift"),
);
if (iosSwiftFiles.length === 0) {
  errors.push("iOS guard scan found 0 .swift files under apps/ios/Sources");
}
const appleKitSwiftFiles = walk(
  path.join(ROOT, "apps/apple/Packages/OrbitAppleKit/Sources"),
  (p) => p.endsWith(".swift"),
);
if (appleKitSwiftFiles.length === 0) {
  errors.push("AppleKit guard scan found 0 .swift files under apps/apple/Packages/OrbitAppleKit/Sources");
}
const swiftFiles = [...iosSwiftFiles, ...appleKitSwiftFiles];
for (const file of swiftFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
  for (let i = 0; i < lines.length; i += 1) {
    if (!/^\s*\.equatable\(\)/.test(lines[i])) continue;
    const prev = i > 0 ? lines[i - 1] : "";
    if (/\.(?:listRowBackground|listRowInsets|listRowSeparator|swipeActions)\b/.test(prev)) {
      errors.push(
        `iOS SwiftUI pitfall: .equatable() placed AFTER .listRow*/.swipeActions at ${rel}:${i + 1} (must wrap view before listRow modifiers)`,
      );
    }
  }
  const codeOnly = lines.map((line) => line.replace(/\/\/.*$/, "")).join("\n");
  if (/\bOrbitStageDockMetrics\.shared\b/.test(codeOnly)) {
    errors.push(
      `Apple architecture red line: OrbitStageDockMetrics.shared global singleton found in ${rel} (use per-pane @Environment(\\.orbitStageDockMetrics))`,
    );
  }
  if (rel.startsWith("apps/ios/Sources/") && /\buserInterfaceIdiom\b/.test(codeOnly)) {
    errors.push(
      `iPhone Duo layout red line: hardcoded userInterfaceIdiom check in ${rel} (use OrbitViewportLayoutClassifier 2D layout classes)`,
    );
  }
}

if (errors.length > 0) {
  console.error(`[check-mobile-guards] FAILED with ${errors.length} error(s):`);
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

console.log(
  `[check-mobile-guards] PASS: Android (${baseStrings.size} trilingual strings), HarmonyOS (${etsFiles.length} .ets + ${ohosRsFiles.length} .rs), Apple (${iosSwiftFiles.length} iOS + ${appleKitSwiftFiles.length} OrbitAppleKit .swift).`,
);
