import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path, { dirname, resolve } from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";

const viewersDir = dirname(fileURLToPath(import.meta.url));
const desktopSrcDir = resolve(viewersDir, "../..");

let server: ViteDevServer;

before(async () => {
  server = await createServer({
    root: resolve(desktopSrcDir, ".."),
    cacheDir: resolve(tmpdir(), `orbit-vite-test-media-preview-${process.pid}`),
    server: { middlewareMode: true, hmr: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
});

after(async () => {
  await server?.close();
});

describe("media link target resolution & lightbox error/fallback UX", () => {
  it("buildMediaLinkPreviewTarget aligns with side-panel scope, suffix cache, and fallbackPath", async () => {
    const { buildMediaLinkPreviewTarget } = await server.ssrLoadModule(
      "/src/state/slices/workspace-slice.ts",
    );

    const snap = {
      selectedHostId: "host_devbox",
      selectedWorkspaceCwd: "/home/ec2-user/Code/agent/mesh-craft-agent",
      selectedAgentId: "ag_remote",
      sidePanelTabs: [],
      activeSidePanelTabId: null,
      hostDetails: {
        host_devbox: {
          host: { host_id: "host_devbox", hostname: "devbox" },
          agents: [
            {
              agent_id: "ag_remote",
              workspace_id: "ws_remote",
              cwd: "/home/ec2-user/Code/agent/mesh-craft-agent",
            },
          ],
          workspaces: [],
          discovered_projects: [],
        },
      },
      workspaceFilesCache: {
        "host_devbox::/home/ec2-user/Code/agent/mesh-craft-agent": [
          "outputs/renders/hero.png",
          "src/main.rs",
        ],
      },
    };

    // 1. Out-of-workspace absolute image keeps full path and active remote host/cwd
    const extImg = buildMediaLinkPreviewTarget(
      snap,
      "/home/ec2-user/.cache/mesh_craft_dev/diffs/DD10105266-2_diff6x.jpg",
    );
    assert.deepEqual(extImg, {
      kind: "image",
      filename: "DD10105266-2_diff6x.jpg",
      path: "/home/ec2-user/.cache/mesh_craft_dev/diffs/DD10105266-2_diff6x.jpg",
      fallbackPath: null,
      hostId: "host_devbox",
      cwd: "/home/ec2-user/Code/agent/mesh-craft-agent",
    });

    // 2. Shortened relative media path resolves via workspaceFilesCache unique suffix
    const relImg = buildMediaLinkPreviewTarget(snap, "hero.png", {
      fallbackPath: "docs/hero.png",
    });
    assert.deepEqual(relImg, {
      kind: "image",
      filename: "hero.png",
      path: "outputs/renders/hero.png",
      fallbackPath: "docs/hero.png",
      hostId: "host_devbox",
      cwd: "/home/ec2-user/Code/agent/mesh-craft-agent",
    });

    // 3. Path inside workspace cwd is normalized to workspace-relative path
    const insideImg = buildMediaLinkPreviewTarget(
      snap,
      "/home/ec2-user/Code/agent/mesh-craft-agent/outputs/renders/hero.png",
    );
    assert.equal(insideImg?.path, "outputs/renders/hero.png");

    // 4. Non-media files return null so they route to Side Panel
    assert.equal(buildMediaLinkPreviewTarget(snap, "src/main.rs"), null);
    assert.equal(buildMediaLinkPreviewTarget(snap, "/tmp/notes.md"), null);
  });

  it("keeps ImageLightbox open for loading/error states, wires fallback & loopback error diagnostics", () => {
    const modalSrc = readFileSync(
      path.join(desktopSrcDir, "components/viewers/media-preview-modal.tsx"),
      "utf8",
    );
    const lightboxSrc = readFileSync(
      path.join(desktopSrcDir, "components/viewers/image-lightbox.tsx"),
      "utf8",
    );

    // MediaPreviewModal must keep ImageLightbox open while loading or errored on Web/legacy fallback
    assert.match(modalSrc, /if\s*\(target\?\.kind\s*===\s*"image"\)\s*\{[\s\S]{0,400}<ImageLightbox[\s\S]{0,200}open=\{true\}/);
    assert.match(modalSrc, /onImageError=\{tryResolveFallbackTarget\}/);
    assert.match(modalSrc, /resolveUniqueCrossHostFileTarget\(/);
    assert.match(modalSrc, /resolveUniqueWorkspaceFileSuffix\(/);
    assert.match(modalSrc, /buildMediaVariantUrl\(directMediaUrl,\s*\{[\s\S]{0,80}kind:\s*"image-preview"/);

    // ImageLightbox opens for external loading/error, diagnoses loopback `/m/` failures, and keeps native wheel hook
    assert.match(lightboxSrc, /const isOpen = open && \(current !== null \|\| loading \|\| Boolean\(error\)\)/);
    assert.match(lightboxSrc, /isLoopbackMediaUrl\(failedItem\.url\)/);
    assert.match(lightboxSrc, /t\("media\.unableToLoadImage"\)/);
    assert.match(lightboxSrc, /t\("common\.retry"\)/);
    assert.match(lightboxSrc, /t\("stage\.openInPanel"\)/);
    assert.doesNotMatch(lightboxSrc, /onWheel=/);
  });
});
