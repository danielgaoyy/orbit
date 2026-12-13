# Orbit Bilingual Showcase & Documentation Site (`apps/docs`)

Production static website and documentation center for **Orbit**, built with **Astro 5 + Starlight** and **Pagefind** static search (native English + CJK Simplified Chinese tokenization, zero backend required).

## Features

- **100% EN + zh-CN Bilingual Parity**: English at root (`/`) and Simplified Chinese at `/zh-cn/`, with instant topbar language switching.
- **Orbital Quiet Precision Editorial Showcase** (`src/components/OrbitLanding.astro` + `src/styles/orbit-theme.css`): Shares Orbit Desktop's OKLCH 258° cool-slate palette, interactive **Personal Agent Fleet Dispatch** topology, embedded interactive desktop demo, differentiation matrix, and copyable quickstart commands.
- **Single-Source Showcase Screenshots**: `scripts/sync-assets.mjs` automatically copies `docs/assets/orbit-desktop-{dark,light}.png` into `public/images/` during `predev`, `prestart`, and `prebuild`. Refresh the source screenshots reproducibly from the repo root via `node apps/desktop/scripts/capture-showcase-screenshots.mjs`.

## Commands

```bash
cd apps/docs
npm ci
npm run dev      # Sync assets and start local dev server
npm run build    # Sync assets, build static site, and generate Pagefind index into dist/
npm run preview  # Preview the built static site locally
```

## Deployment

- **GitHub Pages**: [`.github/workflows/docs-pages.yml`](../../.github/workflows/docs-pages.yml) deploys `apps/docs/dist` via manual `workflow_dispatch` (re-enable `push: branches: [main]` in that workflow once GitHub Pages Actions publishing is enabled in repository Settings). Every PR touching `apps/docs/**` still validates both the interactive desktop demo and the Astro Starlight build inside [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml).
- **Custom domain / Cloudflare Pages**: Set `ORBIT_DOCS_SITE=https://your-domain.example` and `ORBIT_DOCS_BASE=/` before running `npm run build` (GitHub Pages injects `origin` and `base_path` automatically via `actions/configure-pages@v5`).
