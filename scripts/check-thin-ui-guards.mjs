#!/usr/bin/env node
// Fast Thin-UI & Rust-Core Convergence Anti-Regression Guardrails (runs in <1s):
// 1. Blocks top-level Swift type shadowing of public types exported by OrbitAppleLogic
//    inside apps/ios/Sources and apps/macos/Sources.
// 2. Blocks `..Default::default()` silent field drops in UniFFI command-kernel conversions
//    (CommandCatalogQuery / ResolveSlashInputRequest).
// 3. Blocks resurrection of deleted / converged legacy UI copies across iOS, macOS, and Desktop.
// 4. Verifies all converged Wave 1-4 Rust core modules exist and remain bridged across
//    Desktop Tauri, UniFFI, and HarmonyOS N-API with zero cross-bridge drift.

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

function readRel(relPath) {
  return fs.readFileSync(path.join(ROOT, relPath), "utf8");
}

function stripBlockComments(src) {
  return src.replace(/\/\*[\s\S]*?\*\//g, (m) => m.replace(/[^\n]/g, " "));
}

// 1. Apple OrbitAppleLogic top-level type shadowing guard
const logicDir = path.join(ROOT, "apps/apple/Packages/OrbitAppleKit/Sources/OrbitAppleLogic");
const logicFiles = walk(logicDir, (p) => p.endsWith(".swift"));
if (logicFiles.length === 0) {
  errors.push("Thin-UI guard found 0 .swift files under OrbitAppleLogic");
}
const exportedLogicTypes = new Map();
const publicTypeRe =
  /^public\s+(?:(?:final|indirect|nonisolated|@MainActor)\s+)*(?:struct|enum|class|actor|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b/;

for (const file of logicFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  const lines = stripBlockComments(fs.readFileSync(file, "utf8")).split(/\r?\n/);
  for (let i = 0; i < lines.length; i += 1) {
    const code = lines[i].replace(/\/\/.*$/, "");
    const m = publicTypeRe.exec(code);
    if (m) {
      exportedLogicTypes.set(m[1], `${rel}:${i + 1}`);
    }
  }
}

const topLevelTypeRe =
  /^(?:(?:public|internal|private|fileprivate|open)\s+)?(?:(?:final|indirect|nonisolated|@MainActor)\s+)*(?:struct|enum|class|actor|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b/;

for (const appRelDir of ["apps/ios/Sources", "apps/macos/Sources"]) {
  const appFiles = walk(path.join(ROOT, appRelDir), (p) => p.endsWith(".swift"));
  if (appFiles.length === 0) {
    errors.push(`Thin-UI guard found 0 .swift files under ${appRelDir}`);
  }
  for (const file of appFiles) {
    const rel = path.relative(ROOT, file).replace(/\\/g, "/");
    const lines = stripBlockComments(fs.readFileSync(file, "utf8")).split(/\r?\n/);
    for (let i = 0; i < lines.length; i += 1) {
      const code = lines[i].replace(/\/\/.*$/, "");
      const m = topLevelTypeRe.exec(code);
      if (m && exportedLogicTypes.has(m[1])) {
        errors.push(
          `Swift type shadowing violation: ${rel}:${i + 1} redeclares \`${m[1]}\`, already exported by OrbitAppleLogic (${exportedLogicTypes.get(m[1])})`,
        );
      }
    }
  }
}

// 2. UniFFI command-kernel conversion completeness guard (no `..Default::default()`)
const uniffiConvDir = path.join(ROOT, "crates/orbit-ffi-uniffi/src/conversions");
const uniffiConvFiles = walk(uniffiConvDir, (p) => p.endsWith(".rs"));
for (const file of uniffiConvFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  const content = stripBlockComments(fs.readFileSync(file, "utf8"));
  for (const structName of ["CommandCatalogQuery", "ResolveSlashInputRequest"]) {
    const re = new RegExp(`\\b${structName}\\s*\\{([\\s\\S]*?)\\}`, "g");
    let m;
    while ((m = re.exec(content)) !== null) {
      if (m[1].includes("..Default::default()") || m[1].includes("..Default::default")) {
        errors.push(
          `UniFFI command-kernel conversion in ${rel} uses \`..Default::default()\` inside \`${structName}\` (enumerate all fields explicitly)`,
        );
      }
    }
  }
}

// 3. Deleted / converged legacy copy anti-resurrection checks
const iosFiles = walk(path.join(ROOT, "apps/ios/Sources"), (p) => p.endsWith(".swift"));
for (const file of iosFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  if (path.basename(file) === "OrbitPlatformServices.swift") {
    errors.push(`Resurrected deleted dead file: ${rel}`);
  }
  if (path.basename(file) === "OrbitIosStore.swift") {
    const content = stripBlockComments(fs.readFileSync(file, "utf8"));
    for (const deadProp of ["fleetStore", "stageStorePool", "composerDomainStore"]) {
      const propRe = new RegExp(`\\b(?:let|var)\\s+${deadProp}\\b`);
      if (propRe.test(content)) {
        errors.push(`Resurrected deleted dead property \`${deadProp}\` in ${rel}`);
      }
    }
  }
}

const desktopSrcFiles = walk(
  path.join(ROOT, "apps/desktop/src"),
  (p) => (p.endsWith(".ts") || p.endsWith(".tsx")) && !p.endsWith(".test.ts"),
);
for (const file of desktopSrcFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  if (rel.startsWith("apps/desktop/src/lib/ipc/")) continue;
  const content = fs.readFileSync(file, "utf8");
  if (/\bfunction\s+suggestVerifyCommandFromWorkspaceFiles\b/.test(content)) {
    errors.push(
      `Resurrected converged Desktop copy \`suggestVerifyCommandFromWorkspaceFiles\` in ${rel} (use Rust core suggest_workspace_verify_command)`,
    );
  }
}

const macosFiles = walk(path.join(ROOT, "apps/macos/Sources"), (p) => p.endsWith(".swift"));
for (const file of macosFiles) {
  const rel = path.relative(ROOT, file).replace(/\\/g, "/");
  const content = stripBlockComments(fs.readFileSync(file, "utf8"));
  if (/\bfunc\s+looksLikeStandaloneSVG\b/.test(content)) {
    errors.push(
      `Resurrected converged macOS helper \`looksLikeStandaloneSVG\` in ${rel} (use OrbitAppleLogic / Rust detect_diagram_kind)`,
    );
  }
}

// 4. Converged Rust core module & 3-bridge parity guard
const requiredCoreModules = [
  "crates/orbit-client-core/src/safety.rs",
  "crates/orbit-client-core/src/composer/status_shelf.rs",
  "crates/orbit-client-core/src/composer/dispatch.rs",
  "crates/orbit-client-core/src/accounts_projection.rs",
  "crates/orbit-client-core/src/stage/activity_wave.rs",
  "crates/orbit-client-core/src/side_question.rs",
  "crates/orbit-client-core/src/links.rs",
  "crates/orbit-client-core/src/workbench.rs",
  "crates/orbit-client-core/src/math.rs",
];
for (const modPath of requiredCoreModules) {
  if (!fs.existsSync(path.join(ROOT, modPath))) {
    errors.push(`Missing converged Rust client-core module: ${modPath}`);
  }
}

const tauriLib = readRel("apps/desktop/src-tauri/src/lib.rs");
const uniffiHelpers = readRel("crates/orbit-ffi-uniffi/src/helpers.rs");
const ohosNapiConcat = walk(
  path.join(ROOT, "crates/orbit-ffi-ohos/src/napi"),
  (p) => p.endsWith(".rs"),
)
  .map((p) => fs.readFileSync(p, "utf8"))
  .join("\n");

const requiredConvergedExports = [
  { tauri: "summarize_stage_activity_wave", uniffi: "summarize_stage_activity_wave", ohos: "summarize_stage_activity_wave_json" },
  { tauri: "disambiguate_file_paths", uniffi: "disambiguate_file_paths", ohos: "disambiguate_file_paths_json" },
  { tauri: "collect_overview_side_question_entries", uniffi: "collect_overview_side_question_entries", ohos: "collect_overview_side_question_entries_json" },
  { tauri: "classify_external_link", uniffi: "classify_external_link", ohos: "classify_external_link" },
  { tauri: "is_valid_https_reference_url", uniffi: "is_valid_https_reference_url", ohos: "is_valid_https_reference_url" },
  { tauri: "parse_orbit_link_target", uniffi: "parse_orbit_link_target", ohos: "parse_orbit_link_target_json" },
  { tauri: "extract_inline_artifact_directives", uniffi: "extract_inline_artifact_directives", ohos: "extract_inline_artifact_directives_json" },
  { tauri: "resolve_composer_prompt_dispatch", uniffi: "resolve_composer_prompt_dispatch", ohos: "resolve_composer_prompt_dispatch_json" },
  { tauri: "sanitize_composer_draft_utf8", uniffi: "sanitize_composer_draft_utf8", ohos: "sanitize_composer_draft_utf8_json" },
  { tauri: "estimate_context_window_label", uniffi: "estimate_context_window_label", ohos: "estimate_context_window_label" },
  { tauri: "validate_git_branch_name", uniffi: "validate_git_branch_name", ohos: "validate_git_branch_name_json" },
  { tauri: "parse_hunk_header", uniffi: "parse_hunk_header", ohos: "parse_hunk_header_json" },
  { tauri: "normalize_and_validate_patch_path", uniffi: "normalize_and_validate_patch_path", ohos: "normalize_and_validate_patch_path" },
  { tauri: "extract_file_hunks", uniffi: "extract_file_hunks", ohos: "extract_file_hunks_json" },
  { tauri: "build_single_hunk_patch", uniffi: "build_single_hunk_patch", ohos: "build_single_hunk_patch" },
  { tauri: "derive_default_pr_title", uniffi: "derive_default_pr_title", ohos: "derive_default_pr_title" },
  { tauri: "parse_board_markdown", uniffi: "parse_board_markdown", ohos: "parse_board_markdown_json" },
  { tauri: "validate_cron_expr", uniffi: "validate_cron_expr", ohos: "validate_cron_expr_json" },
  { tauri: "describe_cron_expr", uniffi: "describe_cron_expr", ohos: "describe_cron_expr" },
  { tauri: "is_math_code_fence_lang", uniffi: "is_math_code_fence_lang", ohos: "is_math_code_fence_lang" },
  { tauri: "preprocess_markdown_math", uniffi: "preprocess_markdown_math", ohos: "preprocess_markdown_math" },
  { tauri: "render_latex_to_mathml", uniffi: "render_latex_to_mathml", ohos: "render_latex_to_mathml" },
  { tauri: "latex_to_unicode_fallback", uniffi: "latex_to_unicode_fallback", ohos: "latex_to_unicode_fallback_json" },
];

for (const entry of requiredConvergedExports) {
  if (!new RegExp(`\\bstage::${entry.tauri}\\b`).test(tauriLib)) {
    errors.push(`Missing Tauri handler registration \`stage::${entry.tauri}\` in apps/desktop/src-tauri/src/lib.rs`);
  }
  if (!new RegExp(`\\bpub fn ${entry.uniffi}\\b`).test(uniffiHelpers)) {
    errors.push(`Missing UniFFI export \`pub fn ${entry.uniffi}\` in crates/orbit-ffi-uniffi/src/helpers.rs`);
  }
  if (!new RegExp(`\\bpub fn ${entry.ohos}\\b`).test(ohosNapiConcat)) {
    errors.push(`Missing HarmonyOS N-API export \`pub fn ${entry.ohos}\` in crates/orbit-ffi-ohos/src/napi/`);
  }
}

if (errors.length > 0) {
  console.error(`[check-thin-ui-guards] FAILED with ${errors.length} error(s):`);
  for (const err of errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

console.log(
  `[check-thin-ui-guards] PASS: OrbitAppleLogic (${exportedLogicTypes.size} public types unshadowed), ${requiredCoreModules.length} converged Rust kernels, ${requiredConvergedExports.length} x 3-bridge exports verified.`,
);
