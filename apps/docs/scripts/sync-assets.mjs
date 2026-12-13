#!/usr/bin/env node
/**
 * Sync shared showcase screenshots from `docs/assets/` into `apps/docs/public/images/`
 * so large Retina PNGs stay single-sourced in git instead of duplicated across two paths.
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DOCS_APP_DIR = path.resolve(__dirname, "..");
const REPO_ROOT = path.resolve(DOCS_APP_DIR, "..", "..");
const SRC_DIR = path.join(REPO_ROOT, "docs", "assets");
const DEST_DIR = path.join(DOCS_APP_DIR, "public", "images");

const SHARED_IMAGES = [
  "orbit-desktop-dark.png",
  "orbit-desktop-light.png",
];

fs.mkdirSync(DEST_DIR, { recursive: true });

for (const filename of SHARED_IMAGES) {
  const src = path.join(SRC_DIR, filename);
  const dest = path.join(DEST_DIR, filename);
  if (!fs.existsSync(src)) {
    console.error(`[sync-assets] Missing source asset: ${src}`);
    process.exit(1);
  }
  fs.copyFileSync(src, dest);
}
