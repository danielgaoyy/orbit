# `assets/` — Shared Language-Neutral Design & Localization Assets

Canonical single source of truth for cross-platform avatars, trilingual UI strings (`en`, `zh-CN`, `ja`), and filled-outline vector icons shared across macOS, Windows (`WinRust`), iOS, Android, and HarmonyOS NEXT.

## Structure

- `assets/avatars/subagent-avatar.ts` + `subagent-avatars.json`: 24 procedural animal vector portraits (64×64 canvas) compiled to language-neutral JSON for Rust (`apps/windows`), Swift (`OrbitAppleDesign`), Kotlin (`apps/android`), and HarmonyOS (`apps/harmony`).
- `assets/i18n/locales/{en,zh-CN,ja}.ts` + `assets/i18n/{en,zh-CN,ja}.json`: Canonical trilingual string dictionaries consumed directly as pure UTF-8 JSON or typed modules without depending on `apps/desktop`.
- `assets/icons/lucide/ic_lucide_*.svg`: 134 CoreGraphics-expanded single-path filled-outline vector icons.

## Verification

```bash
node scripts/check-shared-assets.mjs --write
node scripts/check-shared-assets.mjs --check
node scripts/gen-mobile-avatars.mjs --check
node scripts/gen-harmony-avatars.mjs --check
node scripts/gen-harmony-strings.mjs --check
node scripts/gen-android-lucide-icons.mjs --check
```
