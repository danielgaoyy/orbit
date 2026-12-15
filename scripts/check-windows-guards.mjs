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
// 7. Verifies Windows release smoke preserves PS 5.1+ & StrictMode guardrails.
// 8. Verifies internal Windows PowerShell 5.1 invocations isolate `PSModulePath` from PowerShell 7 (`pwsh`).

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

        // Static NSIS hooks safety guardrails (R1-#1, R1-#8, R1-#9, QA-#1, QA-#2):
        const hookLines = hooksContent.split(/\r?\n/);
        const macroDefs = new Map();
        const macroUses = new Map();
        let currentMacro = null;
        for (let i = 0; i < hookLines.length; i += 1) {
          const line = hookLines[i];
          const trimmed = line.trim();
          const macroStart = trimmed.match(/^!macro\s+([A-Za-z0-9_]+)/i);
          if (macroStart) {
            currentMacro = { name: macroStart[1], startLine: i + 1, lines: [] };
            macroDefs.set(currentMacro.name, currentMacro);
            continue;
          }
          if (/^!macroend\b/i.test(trimmed)) {
            currentMacro = null;
            continue;
          }
          if (currentMacro) {
            currentMacro.lines.push({ lineno: i + 1, raw: line, trimmed });
          }
          if (!trimmed.startsWith(";")) {
            const insertMatch = trimmed.match(/^!insertmacro\s+([A-Za-z0-9_]+)/i);
            if (insertMatch) {
              const target = insertMatch[1];
              macroUses.set(target, (macroUses.get(target) ?? 0) + 1);
            }
          }
        }

        // 1a. Helper macros expanded multiple times must use parameterized / line-unique labels.
        for (const [macroName, def] of macroDefs.entries()) {
          const useCount = macroUses.get(macroName) ?? 0;
          if (useCount > 1 || macroName.startsWith("_")) {
            for (const entry of def.lines) {
              if (!entry.trimmed || entry.trimmed.startsWith(";")) continue;
              const labelMatch = entry.trimmed.match(/^([A-Za-z_][A-Za-z0-9_${}]*):$/);
              if (labelMatch && !labelMatch[1].includes("${")) {
                errors.push(
                  `${hooksRel}:${entry.lineno}: reusable NSIS macro '${macroName}' defines non-unique label '${labelMatch[1]}:' (parameterize or append \${__LINE__})`,
                );
              }
            }
          }
        }

        // 1b. Standalone NSIS transaction rollback & post-install sidecar verification (R1-R3 #9, #10; R1-R4 #3, #4, #5):
        // NSIS_HOOK_PREINSTALL must NEVER sweep sidecars before install succeeds, must rename to orbit.exe.nsisbackup.*,
        // must retain the exact backup filename in $OrbitStandaloneBackup, must abort on double rename failure,
        // and hooks.nsh must NEVER match or delete protected `orbit.exe.txbackup.*` updater rollback copies.
        if (!/^\s*Var\s+OrbitStandaloneBackup\b/m.test(hooksContent)) {
          errors.push(`${hooksRel}: must declare 'Var OrbitStandaloneBackup' to retain the exact standalone transaction backup path`);
        }
        if (!macroDefs.has("_ORBIT_RESTORE_STANDALONE_BACKUP")) {
          errors.push(`${hooksRel}: must define reusable macro '_ORBIT_RESTORE_STANDALONE_BACKUP' for standalone rollback`);
        }
        if (!/^\s*Function\s+\.onInstFailed\b/m.test(hooksContent)) {
          errors.push(`${hooksRel}: must define 'Function .onInstFailed' invoking standalone sidecar rollback`);
        }
        if (!/^\s*!define\s+MUI_CUSTOMFUNCTION_ABORT\s+[A-Za-z0-9_]+/m.test(hooksContent)) {
          errors.push(`${hooksRel}: must hook user cancellation via '!define MUI_CUSTOMFUNCTION_ABORT ...' for standalone sidecar rollback`);
        }
        if (/^\s*Function\s+\.onUserAbort\b/m.test(hooksContent)) {
          errors.push(`${hooksRel}: must NOT define raw 'Function .onUserAbort' (collides with MUI2; use MUI_CUSTOMFUNCTION_ABORT instead)`);
        }

        const preInstall = macroDefs.get("NSIS_HOOK_PREINSTALL");
        if (preInstall) {
          const activeLines = preInstall.lines.filter((e) => e.trimmed && !e.trimmed.startsWith(";"));
          for (const entry of activeLines) {
            if (/_ORBIT_SWEEP_OLD_SIDECARS/i.test(entry.trimmed) || /\bDelete\b.*orbit\.exe\.(?:old|nsisbackup|txbackup)/i.test(entry.trimmed)) {
              errors.push(
                `${hooksRel}:${entry.lineno}: NSIS_HOOK_PREINSTALL must not sweep retired sidecars before installation succeeds`,
              );
            }
            if (/continuing with direct overwrite/i.test(entry.trimmed)) {
              errors.push(
                `${hooksRel}:${entry.lineno}: NSIS_HOOK_PREINSTALL must Abort on double rename failure instead of continuing with direct overwrite`,
              );
            }
          }
          if (!activeLines.some((e) => /orbit\.exe\.nsisbackup\./i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREINSTALL must retire orbit.exe to orbit.exe.nsisbackup.*`,
            );
          }
          if (!activeLines.some((e) => /StrCpy\s+\$OrbitStandaloneBackup\s+"\$INSTDIR\\orbit\.exe\.nsisbackup\./i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREINSTALL must retain the exact backup filename in $OrbitStandaloneBackup`,
            );
          }
          if (!activeLines.some((e) => /^Abort\b/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREINSTALL must call Abort when both orbit.exe retirement renames fail`,
            );
          }
        }
        const postInstall = macroDefs.get("NSIS_HOOK_POSTINSTALL");
        if (postInstall) {
          const activeLines = postInstall.lines.filter((e) => e.trimmed && !e.trimmed.startsWith(";"));
          const existsIdx = activeLines.findIndex((e) => /IfFileExists\s+"\$INSTDIR\\orbit\.exe"/i.test(e.trimmed));
          const versionExecIdx = activeLines.findIndex((e) => /nsExec::ExecToStack\s+'"\$INSTDIR\\orbit\.exe"\s+--version'/i.test(e.trimmed));
          const versionCheckIdx = activeLines.findIndex((e) => e.trimmed === 'StrCmp $R8 "orbit ${VERSION}" _orbit_postinstall_verify_ok _orbit_postinstall_verify_failed');
          const restoreIdx = activeLines.findIndex((e) => /_ORBIT_RESTORE_STANDALONE_BACKUP/i.test(e.trimmed));
          const deleteBackupIdx = activeLines.findIndex((e) => /Delete\s+"\$OrbitStandaloneBackup"/i.test(e.trimmed));
          const sweepIdx = activeLines.findIndex((e) => /_ORBIT_SWEEP_OLD_SIDECARS/i.test(e.trimmed));
          if (existsIdx < 0 || versionExecIdx < 0 || versionCheckIdx < 0 || sweepIdx < 0 || deleteBackupIdx < 0) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_POSTINSTALL must verify $INSTDIR\\orbit.exe exists, executes --version, and matches \${VERSION} before deleting $OrbitStandaloneBackup or sweeping backups`,
            );
          } else if (!(existsIdx < versionExecIdx && versionExecIdx < versionCheckIdx && versionCheckIdx < deleteBackupIdx && deleteBackupIdx < sweepIdx)) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_POSTINSTALL must execute --version and \${VERSION} verification strictly BEFORE deleting $OrbitStandaloneBackup or sweeping stale backups`,
            );
          }
          if (restoreIdx < 0 || !activeLines.some((e) => /^Abort\b/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_POSTINSTALL must restore $OrbitStandaloneBackup and Abort when post-install sidecar verification fails`,
            );
          }
          if (!activeLines.some((e) => /StrCmp\s+\$R9\s+"5"/i.test(e.trimmed)) || !activeLines.some((e) => /\bMessageBox\b.*MB_ICONEXCLAMATION/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_POSTINSTALL must surface exit code 5 elevation warnings (DetailPrint + MessageBox MB_ICONEXCLAMATION)`,
            );
          }
          if (!activeLines.some((e) => /MessageBox\b.*daemon windows-lifecycle migrate --install-dir "\$INSTDIR"/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_POSTINSTALL elevation recovery must direct users to '"$INSTDIR\\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR"'`,
            );
          }
        }
        for (let i = 0; i < hookLines.length; i += 1) {
          const trimmed = hookLines[i].trim();
          if (!trimmed || trimmed.startsWith(";")) continue;
          if (/txbackup/i.test(trimmed)) {
            errors.push(
              `${hooksRel}:${i + 1}: hooks.nsh must never match or delete protected orbit.exe.txbackup.* updater backups`,
            );
          }
          if (/orbit\s+daemon\s+(?:up\s+--service|down)\b/i.test(trimmed)) {
            errors.push(
              `${hooksRel}:${i + 1}: hooks.nsh must NEVER advise 'orbit daemon up --service' or 'orbit daemon down' for legacy SCM elevation recovery (use 'daemon windows-lifecycle migrate/uninstall-cleanup --install-dir')`,
            );
          }
        }

        // 1c. NSIS_HOOK_PREUNINSTALL runs inside Section Uninstall, must NEVER use installer-only GetParameters/GetOptions,
        // must Abort on exit code 5 (SCM elevation), and must verify zero remaining registrations via
        // `windows-lifecycle status --install-dir` before continuing on ANY other non-zero failure (R1-R4 #3, #4).
        const preUninstall = macroDefs.get("NSIS_HOOK_PREUNINSTALL");
        if (preUninstall) {
          const activeLines = preUninstall.lines.filter((e) => e.trimmed && !e.trimmed.startsWith(";"));
          for (const entry of activeLines) {
            if (/\$\{GetParameters\}|\$\{GetOptions\}/.test(entry.trimmed)) {
              errors.push(
                `${hooksRel}:${entry.lineno}: NSIS_HOOK_PREUNINSTALL must not call installer-only \${GetParameters}/\${GetOptions}; check \$UpdateMode instead`,
              );
            }
            if (/uninstall-cleanup returned.*non-fatal/i.test(entry.trimmed)) {
              errors.push(
                `${hooksRel}:${entry.lineno}: NSIS_HOOK_PREUNINSTALL must NOT treat unresolved uninstall-cleanup failures as non-fatal`,
              );
            }
          }
          if (!activeLines.some((e) => e.trimmed.includes("$UpdateMode"))) {
            errors.push(`${hooksRel}: NSIS_HOOK_PREUNINSTALL must check \$UpdateMode to distinguish upgrades from full uninstall`);
          }
          if (!activeLines.some((e) => /StrCmp\s+\$R9\s+"5"/i.test(e.trimmed)) || activeLines.filter((e) => /^Abort\b/i.test(e.trimmed)).length < 3) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL must Abort on missing CLI, exit code 5, AND any other unresolved uninstall-cleanup failure`,
            );
          }
          if (activeLines.some((e) => /IfFileExists\s+"\$INSTDIR\\orbit\.exe"\s+0\s+_orbit_preuninstall_(?:cli_done|cleanup_done)/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL must NOT skip verification and sweep backups when $INSTDIR\\orbit.exe is missing`,
            );
          }
          const missingAbortIdx = activeLines.findIndex((e) => /^Abort\b.*missing/i.test(e.trimmed));
          const preUninstallSweepIdx = activeLines.findIndex((e) => /_ORBIT_SWEEP_OLD_SIDECARS/i.test(e.trimmed));
          if (
            missingAbortIdx < 0 ||
            preUninstallSweepIdx < 0 ||
            missingAbortIdx >= preUninstallSweepIdx ||
            !activeLines.some((e) => /\$PROFILE\\\.local\\bin\\orbit\.exe/i.test(e.trimmed)) ||
            !activeLines.some((e) => /\$LOCALAPPDATA\\OrbitRuntime\\current\\orbit\.exe/i.test(e.trimmed)) ||
            !activeLines.some((e) => /ReadEnvStr\s+\$R3\s+"ProgramData"/i.test(e.trimmed)) ||
            !activeLines.some((e) => /\$R3\\Orbit\\bin\\orbit\.exe/i.test(e.trimmed))
          ) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL must fall back to verified independent runtime CLIs ($PROFILE\\.local\\bin\\orbit.exe, $LOCALAPPDATA\\OrbitRuntime\\current\\orbit.exe, %ProgramData%\\Orbit\\bin\\orbit.exe) when $INSTDIR\\orbit.exe is missing and Abort BEFORE sweeping backups if zero remaining references cannot be established`,
            );
          }
          if (!activeLines.some((e) => /daemon windows-lifecycle status --install-dir "\$INSTDIR"/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL must verify remaining registrations via 'daemon windows-lifecycle status --install-dir "$INSTDIR"' on non-zero cleanup failures`,
            );
          }
          if (
            !activeLines.some((e, i) => e.trimmed.includes('"install_dir_refs_remaining":false') &&
              activeLines[i + 1]?.trimmed === 'StrCmp $R5 "" _orbit_preuninstall_cleanup_abort') ||
            !activeLines.some((e) => e.trimmed.includes('"scm_matches_install_dir":false')) ||
            !activeLines.some((e) => e.trimmed.includes('"task_names":[]'))
          ) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL status verification must confirm "install_dir_refs_remaining":false, "scm_matches_install_dir":false and "task_names":[] before allowing uninstall to continue`,
            );
          }
          if (!activeLines.some((e) => /MessageBox\b.*daemon windows-lifecycle uninstall-cleanup --install-dir "\$INSTDIR"/i.test(e.trimmed))) {
            errors.push(
              `${hooksRel}: NSIS_HOOK_PREUNINSTALL elevation recovery must direct users to '"$INSTDIR\\orbit.exe" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'`,
            );
          }
        }

        // 1c. Every nsExec::Exec* call must immediately Pop its exit code from the NSIS stack.
        for (let i = 0; i < hookLines.length; i += 1) {
          const trimmed = hookLines[i].trim();
          if (!trimmed || trimmed.startsWith(";")) continue;
          if (/\bnsExec::Exec(?:ToLog|ToStack)?\b/i.test(trimmed)) {
            let nextCodeLine = "";
            for (let j = i + 1; j < hookLines.length; j += 1) {
              const cand = hookLines[j].trim();
              if (!cand || cand.startsWith(";")) continue;
              nextCodeLine = cand;
              break;
            }
            if (!/^Pop\s+\$/i.test(nextCodeLine)) {
              errors.push(
                `${hooksRel}:${i + 1}: nsExec::Exec* must be immediately followed by 'Pop $...' to avoid NSIS stack corruption`,
              );
            }
          }
          // 1d. Never hardcode legacy OrbitDaemon task name or interpolate $INSTDIR inside PowerShell strings.
          if (/\bOrbitDaemon\b/.test(trimmed)) {
            errors.push(
              `${hooksRel}:${i + 1}: hooks.nsh must not hardcode legacy 'OrbitDaemon' task name (use native 'orbit.exe daemon windows-lifecycle')`,
            );
          }
          if (/powershell/i.test(trimmed) && trimmed.includes("$INSTDIR")) {
            errors.push(
              `${hooksRel}:${i + 1}: hooks.nsh must not interpolate $INSTDIR inside inline PowerShell commands`,
            );
          }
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
  if (!ciYml.includes("cargo check --manifest-path apps/desktop/src-tauri/Cargo.toml --release")) {
    errors.push(
      ".github/workflows/ci.yml must validate Windows release-profile Tauri compilation (`cargo check --manifest-path apps/desktop/src-tauri/Cargo.toml --release`)",
    );
  }
  if (!ciYml.includes("tauri bundle") || !ciYml.includes("nsis,msi")) {
    errors.push(
      ".github/workflows/ci.yml must validate unsigned Windows NSIS & MSI packaging in PR CI",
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
  if (!iosDirSheet.includes("OrbitDirectoryPathLogic")) {
    errors.push(
      "apps/ios/Sources/Sheets/DirectoryBrowserSheet.swift must delegate path/breadcrumb/worktree logic to shared OrbitDirectoryPathLogic",
    );
  }
}

// 7. Windows release smoke PS 5.1+ & StrictMode guardrails
const winSmokePs1 = readText("scripts/windows-release-smoke.ps1");
if (winSmokePs1) {
  const smokeCode = winSmokePs1
    .split(/\r?\n/)
    .filter((line) => !line.trim().startsWith("#"))
    .join("\n");
  if (/\$IsWindows\b/.test(smokeCode)) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must not rely on PS7-only $IsWindows (use [System.Environment]::OSVersion.Platform)",
    );
  }
  if (/\.Kill\s*\(\s*\$true\s*\)/.test(smokeCode)) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must not call .NET Core-only Process.Kill($true) (use Stop-ProcessTree / taskkill)",
    );
  }
  if (/(?<!@)\(\s*Get-(?:UninstallEntries|OrbitShortcuts)\s*\)\.Count/.test(smokeCode)) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must wrap @(Get-UninstallEntries).Count / @(Get-OrbitShortcuts).Count for Set-StrictMode safety",
    );
  }
  if (!smokeCode.includes("Get-ProcessCreationUnixSeconds") || !smokeCode.includes("Assert-RegisteredSupervisor")) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must verify daemon CreationDate against daemon.pid StartTime and validate registered supervisor XML",
    );
  }
  if (!smokeCode.includes("/healthz") || /\/health(?![a-zA-Z0-9_-])/.test(smokeCode)) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must query /healthz (shared across N-1 and N), never /health",
    );
  }
  if (!smokeCode.includes("Get-TerminalShimSocketPath") || !smokeCode.includes("Assert-SurvivingShim")) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must compute exact SHA-256 p_<16hex>.sock shim paths and revalidate surviving shims across upgrades",
    );
  }
  if (/releases\?per_page=20\b/.test(smokeCode)) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must not use single-page releases?per_page=20 lookup (use paginated per_page=100&page=$PageNum)",
    );
  }
  if (
    !smokeCode.includes("Find-PreviousReleaseAssetPaginated") ||
    !/releases\?per_page=\$PageSize&page=\$PageNum/.test(smokeCode) ||
    !smokeCode.includes("Invoke-SmokeSelfTest")
  ) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must paginate GitHub Releases (per_page=100&page=...) via Find-PreviousReleaseAssetPaginated and include Invoke-SmokeSelfTest",
    );
  }
  if (
    !smokeCode.includes("Test-OrbitDaemonExecutionCommand") ||
    !smokeCode.includes("Split-OrbitWindowsCommandLine") ||
    smokeCode.includes("Test-DaemonRoleCommand")
  ) {
    errors.push(
      "scripts/windows-release-smoke.ps1 must use exact token-based CLI grammar matcher Test-OrbitDaemonExecutionCommand (never regex Test-DaemonRoleCommand)",
    );
  }
}

// 8. Windows PowerShell 5.1 PSModulePath isolation guardrails
// When Orbit is launched from PowerShell 7 (`pwsh.exe`), inherited `PSModulePath` starts with
// `PowerShell\7\Modules`, causing inbox Windows PowerShell 5.1 (`powershell.exe`) to fail with
// `CouldNotAutoloadMatchingModule` for core cmdlets such as `Get-Acl`.
const shimPrivateRs = readText("crates/orbit-shim/src/private.rs");
if (shimPrivateRs) {
  if (
    !shimPrivateRs.includes("windows_powershell5_modules_dir") ||
    !/\.env\(\s*"PSModulePath"\s*,\s*windows_powershell5_modules_dir\(&root\)\s*\)/.test(shimPrivateRs)
  ) {
    errors.push(
      "crates/orbit-shim/src/private.rs must isolate PSModulePath via windows_powershell5_modules_dir(&root) when invoking Windows PowerShell 5.1",
    );
  }
}

const winAclRs = readText("crates/orbit-client-core/src/windows_acl.rs");
if (winAclRs) {
  const prodWinAcl = winAclRs.split("#[cfg(test)]")[0] ?? winAclRs;
  if (
    !prodWinAcl.includes("pub fn powershell5_command()") ||
    !prodWinAcl.includes('"PSModulePath"') ||
    !prodWinAcl.includes(String.raw`WindowsPowerShell\v1.0\Modules`)
  ) {
    errors.push(
      "crates/orbit-client-core/src/windows_acl.rs must expose powershell5_command() isolating PSModulePath to System32\\WindowsPowerShell\\v1.0\\Modules",
    );
  }
  if (/system_tool\s*\(\s*r#"WindowsPowerShell\\v1\.0\\powershell\.exe"#|system_tool\s*\(\s*r"WindowsPowerShell\\v1\.0\\powershell\.exe"/.test(prodWinAcl)) {
    errors.push(
      "crates/orbit-client-core/src/windows_acl.rs production code must route Windows PowerShell 5.1 through powershell5_command(), not system_tool()",
    );
  }
}

if (winServiceRs) {
  if (
    !winServiceRs.includes("fn powershell5_cmd()") ||
    !winServiceRs.includes('"PSModulePath"') ||
    !winServiceRs.includes(String.raw`WindowsPowerShell\v1.0\Modules`)
  ) {
    errors.push(
      "crates/orbit-cli/src/service/windows.rs must define powershell5_cmd() isolating PSModulePath to System32\\WindowsPowerShell\\v1.0\\Modules",
    );
  }
  const rawPs5Calls =
    winServiceRs.match(/WindowsPowerShell\\v1\.0\\powershell\.exe/g) ?? [];
  if (rawPs5Calls.length !== 1) {
    errors.push(
      `crates/orbit-cli/src/service/windows.rs has ${rawPs5Calls.length} WindowsPowerShell\\v1.0\\powershell.exe references; route all PowerShell 5.1 calls through powershell5_cmd()`,
    );
  }
}

const relayLibRs = readText("crates/orbit-relay/src/lib.rs");
if (relayLibRs) {
  if (
    !relayLibRs.includes('"PSModulePath"') ||
    !relayLibRs.includes(String.raw`System32\WindowsPowerShell\v1.0\Modules`)
  ) {
    errors.push(
      "crates/orbit-relay/src/lib.rs must isolate PSModulePath to System32\\WindowsPowerShell\\v1.0\\Modules when invoking Windows PowerShell 5.1",
    );
  }
}

const voiceLocalRs = readText("crates/orbit-daemon/src/voice/local.rs");
if (voiceLocalRs) {
  if (
    !voiceLocalRs.includes('"PSModulePath"') ||
    !voiceLocalRs.includes("windows_powershell5_modules_dir")
  ) {
    errors.push(
      "crates/orbit-daemon/src/voice/local.rs must isolate PSModulePath via windows_powershell5_modules_dir when invoking Windows PowerShell 5.1 TTS",
    );
  }
}

const updaterRs = readText("apps/desktop/src-tauri/src/updater.rs");
if (updaterRs) {
  if (!updaterRs.includes("orbit_client_core::windows_acl::powershell5_command()")) {
    errors.push(
      "apps/desktop/src-tauri/src/updater.rs must invoke Windows PowerShell 5.1 via orbit_client_core::windows_acl::powershell5_command()",
    );
  }
  const prodUpdater = updaterRs.split("#[cfg(test)]")[0] ?? updaterRs;
  const barePs5 = prodUpdater.match(/Command::new\s*\(\s*"powershell\.exe"\s*\)/g) ?? [];
  // Only the #[cfg(not(windows))] compile-only branch may retain bare Command::new("powershell.exe").
  if (barePs5.length > 1) {
    errors.push(
      `apps/desktop/src-tauri/src/updater.rs has ${barePs5.length} bare Command::new("powershell.exe") calls; use orbit_client_core::windows_acl::powershell5_command() on Windows`,
    );
  }
}

const shellPrefsRs = readText("apps/desktop/src-tauri/src/shell_prefs.rs");
if (shellPrefsRs) {
  if (
    !shellPrefsRs.includes("orbit_client_core::windows_acl::powershell5_command()") ||
    /Command::new\s*\(\s*"powershell\.exe"\s*\)/.test(shellPrefsRs)
  ) {
    errors.push(
      "apps/desktop/src-tauri/src/shell_prefs.rs must invoke Windows PowerShell 5.1 via orbit_client_core::windows_acl::powershell5_command()",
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
