# Orbit Brand Identity & Icon Pipeline

Orbit's brand mark is **"Sliced O"**: a bold circular ring intersected by a `-28°` orbital arc (front pass occluding the ring) with a semantic success-green satellite (`#3ED598` dark / `#0F7B55` light) in the upper right. Colors adhere to the monochrome + semantic signal constraints in [`desktop-design-system.md`](desktop-design-system.md).

## 1. Canonical SVG Sources (`docs/assets/brand/`)

| File | Purpose |
| --- | --- |
| `orbit-app-icon.svg` | Rounded squircle app icon (824 px inside a 1024 px canvas with shadow and edge highlight) for macOS Desktop and legacy Android launchers |
| `orbit-app-icon-fullbleed.svg` | Full-bleed opaque square cropped by iOS, Android, and HarmonyOS launchers |
| `orbit-mark.svg` | Flat `currentColor` mark shared by the docs site (`OrbitMark.astro`) and favicon |
| `orbit-mark-dark.svg` / `orbit-mark-light.svg` | Fixed-color marks for dark and light backgrounds |
| `orbit-favicon.svg` | Dark square favicon (`apps/docs/public/favicon.svg`) legible on both light and dark browser tab bars |
| `orbit-tray-template.svg` | macOS menu bar template image (pure black + alpha; tinted automatically by AppKit) |

All SVGs are generated parametrically by [`scripts/brand/generate-brand-svgs.py`](../../scripts/brand/generate-brand-svgs.py). **Never hand-edit individual platform PNGs.**

## 2. Regenerating All Platform Icons

```bash
python3 scripts/brand/generate-brand-svgs.py docs/assets/brand
(cd apps/docs && npm ci) && node scripts/brand/render-icons.mjs
```

`render-icons.mjs` outputs Android `mipmap-*`, HarmonyOS `app_icon` / `startIcon`, and iOS `AppIcon.appiconset` (alpha-stripped per `Contents.json`).

## 3. macOS Menu Bar Template Rules

- `apps/macos` renders the menu bar status item as a template image (`isTemplate = true`) so AppKit tints it automatically across light and dark menu bars.
- Template images must contain only pure black + alpha at `36 px` height (`18 pt @2x`), tightly cropped to match macOS status-bar optical height.
- The satellite separates from the ring via a cutout stroke so it remains legible in monochrome.
