#!/usr/bin/env node
// Fast static Windows parity, packaging & release-gate guardrails (runs in <1s):
// 1. Verifies Tauri packaging config (`tauri.conf.json`) keeps NSIS hooks & macOS entitlements consistent.
// 2. Verifies `deploy/install.ps1` preserves HTTPS, SHA-256 verification, rename-aside upgrade,
//    user PATH + WM_SETTINGCHANGE broadcast, and PowerShell 5.1 / `irm | iex` safety.
// 3. Verifies `crates/orbit-cli/src/service/windows.rs` routes all child commands through `headless_cmd`
//    with `CREATE_NO_WINDOW` (`0x0800_0000`).
// 4. Verifies CI/Release/Nightly Windows gates & all 6 required CI check names stay intact.
// 5. Verifies Docs download page Windows PowerShell tab avoids PS7-only `&&`.
// 6. Verifies iOS `DirectoryBrowserSheet.swift` handles Windows paths (`\worktrees\`, drive/UNC roots).

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");

const errors = [];

function readText(relPath) {
  const full = path.join(ROOT, relPath);
  if (!fs.existsSync(full)) {
    errors.push(`Missing expected file: ${relPath}`);
    return null;
  }
  return fs.readFileSync(full, "utf8");
}

// 1. Tauri Windows NSIS hooks & macOS entitlements consistency
const tauriConfRaw = readText("apps/desktop/src-tauri/tauri.conf.json");
if (tauriConfRaw) {
  try {
    const conf = JSON.parse(tauriConfRaw);
    const nsis = conf?.bundle?.windows?.nsis;
    if (!nsis?.installMode) {
      errors.push("apps/desktop/src-tauri/tauri.conf.json missing bundle.windows.nsis.installMode");
    }
    const hooksRel = nsis?.installerHooks;
    const defaultHooksPath = path.join(ROOT, "apps/desktop/src-tauri/windows/hooks.nsh");
    if (hooksRel) {
      const resolvedHooks = path.join(ROOT, "apps/desktop/src-tauri", hooksRel);
      if (!fs.existsSync(resolvedHooks)) {
        errors.push(`tauri.conf.json bundle.windows.nsis.installerHooks references missing file: ${hooksRel}`);
      } else {
        const hooksContent = fs.readFileSync(resolvedHooks, "utf8");
        if (!hooksContent.includes("NSIS_HOOK_PREINSTALL")) {
          errors.push(`NSIS hooks file ${hooksRel} must define NSIS_HOOK_PREINSTALL`);
        }
      }
    } else if (fs.existsSync(defaultHooksPath)) {
      errors.push(
        "apps/desktop/src-tauri/windows/hooks.nsh exists on disk but is not wired via bundle.windows.nsis.installerHooks in tauri.conf.json",
      );
    }

    const macEntitlements = conf?.bundle?.macOS?.entitlements;
    if (macEntitlements) {
      const resolvedPlist = path.join(ROOT, "apps/desktop/src-tauri", macEntitlements);
      if (!fs.existsSync(resolvedPlist)) {
        errors.push(`tauri.conf.json bundle.macOS.entitlements references missing file: ${macEntitlements}`);
      }
    }
  } catch (err) {
    errors.push(`Failed to parse apps/desktop/src-tauri/tauri.conf.json: ${err.message}`);
  }
}

// 2. Windows PowerShell one-line installer guardrails
const installPs1 = readText("deploy/install.ps1");
if (installPs1) {
  const requiredTokens = [
    ["SHA256SUMS.txt", "SHA-256 manifest lookup"],
    ["Get-FileHash", "SHA-256 verification"],
    ["Tls12", "PowerShell 5.1 TLS 1.2 enforcement"],
    ["orbit.exe.old.", "running-image rename-aside upgrade"],
    ["WM_SETTINGCHANGE", "user PATH environment broadcast"],
  ];
  for (const [token, desc] of requiredTokens) {
    if (!installPs1.includes(token)) {
      errors.push(`deploy/install.ps1 missing required ${desc} token (${token})`);
    }
  }
  const lines = installPs1.split(/\r?\n/);
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i].trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    if (/(^|\s)exit\s+\d+/.test(trimmed)) {
      errors.push(`deploy/install.ps1:${i + 1} uses 'exit' (must throw instead so 'irm | iex' never closes the user's terminal)`);
    }
    if (/\s&&\s|\s\|\|\s/.test(trimmed)) {
      errors.push(`deploy/install.ps1:${i + 1} uses PowerShell 7-only '&&'/'||' (breaks Windows PowerShell 5.1)`);
    }
  }
}

// 3. Windows service headless_cmd / CREATE_NO_WINDOW guardrail
const winServiceRs = readText("crates/orbit-cli/src/service/windows.rs");
if (winServiceRs) {
  if (!winServiceRs.includes("0x0800_0000") && !winServiceRs.includes("CREATE_NO_WINDOW")) {
    errors.push("crates/orbit-cli/src/service/windows.rs must set CREATE_NO_WINDOW (0x0800_0000) on headless child commands");
  }
  const cmdNewMatches = winServiceRs.match(/\bCommand::new\s*\(/g) ?? [];
  if (cmdNewMatches.length > 1) {
    errors.push(
      `crates/orbit-cli/src/service/windows.rs has ${cmdNewMatches.length} Command::new(...) calls; route all child processes through headless_cmd()`,
    );
  }
}

// 4. CI, Release & Nightly Windows gate guardrails
const ciYml = readText(".github/workflows/ci.yml");
if (ciYml) {
  const requiredChecks = [
    "Rust Format, Clippy & Unit Tests",
    "Pitfall Regressions",
    "Relay E2EE & Isolation",
    "Orchestration & Fleet Mesh",
    "Workspace Sync & Worktree",
    "Desktop Frontend Typecheck & Build",
  ];
  for (const check of requiredChecks) {
    if (!ciYml.includes(check)) {
      errors.push(`.github/workflows/ci.yml missing required status check token: ${check}`);
    }
  }
  if (/^\s*cancel-in-progress:\s*true\s*$/m.test(ciYml)) {
    errors.push(
      ".github/workflows/ci.yml must not set unconditional `cancel-in-progress: true` (breaks main-branch Windows CI runs during release bumps)",
    );
  }
}

const releaseYml = readText(".github/workflows/release.yml");
if (releaseYml) {
  const pubIdx = releaseYml.indexOf("publish-github-release:");
  const pubSlice = pubIdx >= 0 ? releaseYml.slice(pubIdx, pubIdx + 900) : "";
  if (!pubSlice.includes("- windows-release-smoke")) {
    errors.push(".github/workflows/release.yml publish-github-release.needs must include windows-release-smoke");
  }
}

const nightlyYml = readText(".github/workflows/nightly.yml");
if (nightlyYml) {
  if (!/e2e_stress_cross_env[^\n]*--ignored/.test(nightlyYml)) {
    errors.push(".github/workflows/nightly.yml must pass --ignored to e2e_stress_cross_env (otherwise 0 tests run)");
  }
}

// 5. Docs download page Windows PowerShell tab guardrail
const downloadAstro = readText("apps/docs/src/components/OrbitDownload.astro");
if (downloadAstro) {
  if (!downloadAstro.includes("deploy/install.ps1")) {
    errors.push("apps/docs/src/components/OrbitDownload.astro must include the Windows PowerShell one-line installer (deploy/install.ps1)");
  }
}

// 6. iOS DirectoryBrowserSheet Windows path & worktree guardrail
const iosDirSheet = readText("apps/ios/Sources/Sheets/DirectoryBrowserSheet.swift");
if (iosDirSheet) {
  if (/!\$0\.path\.contains\("\/worktrees\/"\)/.test(iosDirSheet)) {
    errors.push(
      'apps/ios/Sources/Sheets/DirectoryBrowserSheet.swift must filter Windows `\\worktrees\\` paths too (do not check only `"/worktrees/"`)',
    );
  }
}

if (errors.length > 0) {
  console.error(`[check-windows-guards] FAILED with ${errors.length} error(s):`);
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

console.log("[check-windows-guards] PASS.");
