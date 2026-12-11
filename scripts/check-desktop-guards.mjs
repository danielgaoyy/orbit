#!/usr/bin/env node
// Fast static guardrails for Orbit Desktop (runs in <1s):
// 1. Verifies every Tauri IPC command invoked from apps/desktop/src is registered
//    in tauri::generate_handler![...] inside apps/desktop/src-tauri/src/lib.rs.
// 2. Prevents React 19 useSyncExternalStore (#185) infinite re-render regressions by
//    blocking .map() / .filter() allocations inside useOrbitSelector(...).
// 3. Verifies apps/desktop/package.json test script executes all src/**/*.test.ts.
// 4. Verifies apps/desktop/src-tauri/Cargo.toml avoids staticlib/cdylib 3x thin-LTO.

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

// 1. Tauri IPC registration parity
const tauriLib = fs.readFileSync(
  path.join(ROOT, "apps/desktop/src-tauri/src/lib.rs"),
  "utf8",
);
const handlerMatch = /tauri::generate_handler!\[([\s\S]*?)\]/.exec(tauriLib);
if (!handlerMatch) {
  errors.push("Could not locate `tauri::generate_handler![...]` in apps/desktop/src-tauri/src/lib.rs");
} else {
  const stripped = handlerMatch[1].replace(/\/\/[^\n]*/g, "");
  const registered = new Set(
    (stripped.match(/[a-zA-Z0-9_:]+/g) ?? []).map((item) => item.split("::").pop()),
  );

  const tsFiles = walk(
    path.join(ROOT, "apps/desktop/src"),
    (p) => (p.endsWith(".ts") || p.endsWith(".tsx")) && !p.endsWith(".test.ts"),
  );

  const invokeRe =
    /\b(?:invoke|invokeOrFallback|invokeTauri|invokeRequired)(?:<[^>()]*>)?\(\s*["']([a-zA-Z0-9_]+)["']/g;
  const invoked = new Map();
  for (const file of tsFiles) {
    const rel = path.relative(ROOT, file);
    const content = fs.readFileSync(file, "utf8");
    let m;
    while ((m = invokeRe.exec(content)) !== null) {
      const cmd = m[1];
      if (!registered.has(cmd)) {
        errors.push(`Unregistered Tauri command "${cmd}" invoked in ${rel}`);
      }
      invoked.set(cmd, rel);
    }

    // 2. React 19 useOrbitSelector stability guardrail
    const lines = content.split(/\r?\n/);
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i];
      if (!line.includes("useOrbitSelector(")) continue;
      if (line.includes("// selector-guard: ignore")) continue;
      if (/\.(?:map|filter)\s*\(/.test(line)) {
        errors.push(
          `React #185 risk: inline .map()/.filter() inside useOrbitSelector at ${rel}:${i + 1}`,
        );
      }
    }
  }

  console.log(
    `[check-desktop-guards] Checked ${invoked.size} invoked IPC commands against ${registered.size} registered Tauri handlers across ${tsFiles.length} TS/TSX files.`,
  );
}

// 3. Ensure `npm test` covers the entire desktop `src/**/*.test.ts` tree
const desktopPkg = JSON.parse(
  fs.readFileSync(path.join(ROOT, "apps/desktop/package.json"), "utf8"),
);
const testScript = desktopPkg.scripts?.test ?? "";
if (!testScript.includes("src/**/*.test.ts")) {
  errors.push(
    `apps/desktop/package.json scripts.test must cover "src/**/*.test.ts" (got: ${JSON.stringify(testScript)})`,
  );
}

// 4. Ensure `apps/desktop/src-tauri/Cargo.toml` does not regress to staticlib/cdylib 3x LTO builds
const tauriCargo = fs.readFileSync(
  path.join(ROOT, "apps/desktop/src-tauri/Cargo.toml"),
  "utf8",
);
if (/crate-type\s*=\s*\[[^\]]*(?:staticlib|cdylib)/.test(tauriCargo)) {
  errors.push(
    'apps/desktop/src-tauri/Cargo.toml crate-type should remain ["rlib"] (staticlib/cdylib triggers 3x Release thin-LTO)',
  );
}

if (errors.length > 0) {
  console.error(`[check-desktop-guards] FAILED with ${errors.length} error(s):`);
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

console.log("[check-desktop-guards] PASS.");
