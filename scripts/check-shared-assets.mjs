#!/usr/bin/env node
/**
 * Synchronizes and verifies language-neutral JSON single-source-of-truth files under `assets/`
 * (`assets/avatars/subagent-avatars.json` and `assets/i18n/{en,zh-CN,ja}.json`) plus the 134
 * filled-outline SVGs under `assets/icons/lucide/`, so Swift (macOS / iOS), Kotlin (Android),
 * and HarmonyOS tooling never require TypeScript parsing at build time.
 *
 * Usage:
 *   node scripts/check-shared-assets.mjs --write
 *   node scripts/check-shared-assets.mjs --check
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const writeMode = process.argv.includes("--write");

function fail(msg) {
  console.error(`[check-shared-assets] ERROR: ${msg}`);
  process.exit(1);
}

function syncOrVerifyJson(relPath, data) {
  const fullPath = path.join(ROOT, relPath);
  const serialized = `${JSON.stringify(data, null, 2)}\n`;
  if (writeMode) {
    fs.mkdirSync(path.dirname(fullPath), { recursive: true });
    fs.writeFileSync(fullPath, serialized, "utf8");
    return;
  }
  if (!fs.existsSync(fullPath)) {
    fail(`Missing generated JSON asset ${relPath} (run with --write)`);
  }
  const actual = fs.readFileSync(fullPath, "utf8");
  if (actual !== serialized) {
    fail(`Out-of-sync JSON asset ${relPath} (run \`node scripts/check-shared-assets.mjs --write\`)`);
  }
}

const avatarMod = await import(
  pathToFileURL(path.join(ROOT, "assets/avatars/subagent-avatar.ts")).href
);
if (!Array.isArray(avatarMod.SUBAGENT_AVATAR_ROSTER) || avatarMod.SUBAGENT_AVATAR_ROSTER.length !== 24) {
  fail("Expected 24 subagent avatars in assets/avatars/subagent-avatar.ts");
}
syncOrVerifyJson("assets/avatars/subagent-avatars.json", avatarMod.SUBAGENT_AVATAR_ROSTER);

const [{ en }, { zhCN }, { ja }] = await Promise.all([
  import(pathToFileURL(path.join(ROOT, "assets/i18n/locales/en.ts")).href),
  import(pathToFileURL(path.join(ROOT, "assets/i18n/locales/zh-CN.ts")).href),
  import(pathToFileURL(path.join(ROOT, "assets/i18n/locales/ja.ts")).href),
]);

const enKeys = Object.keys(en).sort();
for (const [lang, dict] of [
  ["zh-CN", zhCN],
  ["ja", ja],
]) {
  const keys = Object.keys(dict).sort();
  if (keys.length !== enKeys.length) {
    fail(`Locale ${lang} key count (${keys.length}) != en (${enKeys.length})`);
  }
}

syncOrVerifyJson("assets/i18n/en.json", en);
syncOrVerifyJson("assets/i18n/zh-CN.json", zhCN);
syncOrVerifyJson("assets/i18n/ja.json", ja);

const iconDir = path.join(ROOT, "assets/icons/lucide");
const icons = fs.existsSync(iconDir)
  ? fs.readdirSync(iconDir).filter((f) => /^ic_lucide_[a-z0-9_]+\.svg$/.test(f))
  : [];
if (icons.length < 130) {
  fail(`Expected >= 130 canonical icons in assets/icons/lucide, found ${icons.length}`);
}

console.log(
  `[check-shared-assets] ${writeMode ? "WROTE" : "PASS"}: 24 JSON avatars, ${enKeys.length}x3 JSON i18n keys, ${icons.length} Lucide SVGs.`
);
