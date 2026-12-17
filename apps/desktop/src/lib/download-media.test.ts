import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import path, { dirname, resolve } from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { createServer, type ViteDevServer } from "vite";

const __dirname = dirname(fileURLToPath(import.meta.url));
const desktopRoot = resolve(__dirname, "../..");

function walkFiles(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walkFiles(full, out);
    } else if (entry.isFile()) {
      out.push(full);
    }
  }
  return out;
}

describe("unified local Save-As downloads (download-media)", () => {
  let server: ViteDevServer;
  let mod: typeof import("./download-media");

  before(async () => {
    server = await createServer({
      root: desktopRoot,
      server: { middlewareMode: true, hmr: false, ws: false },
      appType: "custom",
      logLevel: "silent",
    });
    mod = (await server.ssrLoadModule("/src/lib/download-media.ts")) as typeof import("./download-media");
  });

  after(async () => {
    await server.close();
  });

  it("uint8ArrayToBase64 encodes large multi-chunk buffers accurately", () => {
    const size = 0x8000 * 2 + 17;
    const input = new Uint8Array(size);
    for (let i = 0; i < size; i += 1) {
      input[i] = i % 251;
    }
    const b64 = mod.uint8ArrayToBase64(input);
    const decoded = Buffer.from(b64, "base64");
    assert.equal(decoded.length, input.length);
    assert.deepEqual(new Uint8Array(decoded), input);
  });

  it("routes Desktop media/file downloads and blob URLs through native Save As IPC", async () => {
    const mediaCalls: Array<Record<string, unknown>> = [];
    const localCalls: Array<Record<string, unknown>> = [];
    const browserDownloads: Array<{ url: string; filename: string }> = [];
    const toasts: string[] = [];

    const baseDeps: import("./download-media").DownloadRuntimeDeps = {
      isTauri: () => true,
      saveMediaFile: async (params) => {
        mediaCalls.push(params as unknown as Record<string, unknown>);
        return "/Users/test/Downloads/diff.jpg";
      },
      saveLocalFile: async (params) => {
        localCalls.push(params as unknown as Record<string, unknown>);
        return "/Users/test/Downloads/pasted.png";
      },
      readWorkspaceFile: async () => {
        throw new Error("should not call readWorkspaceFile on Tauri");
      },
      fetchBlobBytes: async () => new Uint8Array([0x89, 0x50, 0x4e, 0x47]),
      triggerBrowserUrlDownload: (url, filename) => {
        browserDownloads.push({ url, filename });
      },
      triggerBrowserBlobDownload: () => {
        throw new Error("should not use browser Blob download on Tauri");
      },
      showToast: (msg) => {
        toasts.push(msg);
      },
    };

    // 1. Remote host path uses saveMediaFile and emits saved toast
    const savedRemote = await mod.downloadMediaFile(
      {
        hostId: "host_remote",
        cwd: "/home/dev/repo",
        path: "/home/dev/.cache/diffs/diff.jpg",
        url: "http://127.0.0.1:45123/m/tok/1/diff.jpg",
        filename: "diff.jpg",
      },
      baseDeps,
    );
    assert.equal(savedRemote, "/Users/test/Downloads/diff.jpg");
    assert.equal(mediaCalls.length, 1);
    assert.equal(mediaCalls[0].hostId, "host_remote");
    assert.equal(mediaCalls[0].path, "/home/dev/.cache/diffs/diff.jpg");
    assert.equal(toasts.length, 1);
    assert.match(toasts[0], /diff\.jpg/);

    // 2. Loopback preview URL without explicit path strips preview params and requests download=1
    await mod.downloadMediaFile(
      {
        url: "http://127.0.0.1:45123/m/tok/2/photo.png?preview=1&w=1280&q=82",
        filename: "photo.png",
      },
      baseDeps,
    );
    assert.equal(mediaCalls.length, 2);
    assert.equal(
      mediaCalls[1].path,
      "http://127.0.0.1:45123/m/tok/2/photo.png?download=1",
    );

    // 3. In-memory blob: URL on Tauri uses saveLocalFile (never WKWebView <a download>)
    const savedBlob = await mod.downloadMediaFile(
      {
        url: "blob:http://localhost/fake-image-id",
        filename: "pasted.png",
      },
      baseDeps,
    );
    assert.equal(savedBlob, "/Users/test/Downloads/pasted.png");
    assert.equal(localCalls.length, 1);
    assert.equal(localCalls[0].suggestedFilename, "pasted.png");
    assert.equal(
      localCalls[0].contentBase64,
      Buffer.from([0x89, 0x50, 0x4e, 0x47]).toString("base64"),
    );
    assert.equal(browserDownloads.length, 0);

    // 4. User cancelling native Save As emits zero toasts
    const cancelToasts: string[] = [];
    const cancelled = await mod.downloadMediaFile(
      { hostId: "local", cwd: "/repo", path: "a.png", filename: "a.png" },
      {
        ...baseDeps,
        saveMediaFile: async () => null,
        showToast: (m) => cancelToasts.push(m),
      },
    );
    assert.equal(cancelled, null);
    assert.equal(cancelToasts.length, 0);
  });

  it("saveTextFile routes Desktop saves via native Save As and respects cancel / toast options", async () => {
    const localCalls: Array<Record<string, unknown>> = [];
    const toasts: string[] = [];

    const deps: import("./download-media").DownloadRuntimeDeps = {
      isTauri: () => true,
      saveMediaFile: async () => null,
      saveLocalFile: async (params) => {
        localCalls.push(params as unknown as Record<string, unknown>);
        return "/Users/test/Downloads/orbit-mermaid-diagram.svg";
      },
      readWorkspaceFile: async () => {
        throw new Error("unused");
      },
      fetchBlobBytes: async () => new Uint8Array(),
      triggerBrowserUrlDownload: () => {
        throw new Error("unused");
      },
      triggerBrowserBlobDownload: () => {
        throw new Error("unused");
      },
      showToast: (m) => toasts.push(m),
    };

    const saved = await mod.saveTextFile(
      {
        filename: "orbit-mermaid-diagram.svg",
        content: "<svg></svg>",
        mimeType: "image/svg+xml;charset=utf-8",
        dialogTitle: "Save Diagram",
      },
      deps,
    );
    assert.equal(saved, "/Users/test/Downloads/orbit-mermaid-diagram.svg");
    assert.equal(localCalls.length, 1);
    assert.equal(localCalls[0].suggestedFilename, "orbit-mermaid-diagram.svg");
    assert.equal(localCalls[0].content, "<svg></svg>");
    assert.equal(localCalls[0].dialogTitle, "Save Diagram");
    assert.equal(toasts.length, 1);

    // Cancel returns null without emitting a toast
    const cancelledToasts: string[] = [];
    const cancelled = await mod.saveTextFile(
      { filename: "audit.jsonl", content: "{}\n" },
      {
        ...deps,
        saveLocalFile: async () => null,
        showToast: (m) => cancelledToasts.push(m),
      },
    );
    assert.equal(cancelled, null);
    assert.equal(cancelledToasts.length, 0);

    // throwOnError propagates failures when requested by modal/settings callers
    await assert.rejects(
      () =>
        mod.saveTextFile(
          {
            filename: "diag.json",
            content: "{}",
            showToast: false,
            throwOnError: true,
          },
          {
            ...deps,
            saveLocalFile: async () => {
              throw new Error("disk full");
            },
          },
        ),
      /disk full/,
    );
  });

  it("Web fallback fetches non-media workspace files via readWorkspaceFile instead of broken relative links", async () => {
    const urlDownloads: Array<{ url: string; filename: string }> = [];
    const blobDownloads: Array<{ text: string; type: string; filename: string }> = [];
    const toasts: string[] = [];

    const deps: import("./download-media").DownloadRuntimeDeps = {
      isTauri: () => false,
      saveMediaFile: async () => {
        throw new Error("no Tauri on Web");
      },
      saveLocalFile: async () => {
        throw new Error("no Tauri on Web");
      },
      readWorkspaceFile: async (_hostId, _cwd, filePath) => {
        if (filePath.endsWith(".png")) {
          return {
            host_id: "h1",
            cwd: "/repo",
            path: filePath,
            resolved_path: filePath,
            language: "binary",
            content_kind: "image",
            mime_type: "image/png",
            content: Buffer.from([1, 2, 3, 4]).toString("base64"),
            size_bytes: 4,
            truncated: false,
            etag: null,
            mtime_unix_ms: null,
            writable: false,
            line_ending: "lf",
            highlighted_lines: [],
            markdown_blocks: [],
          };
        }
        return {
          host_id: "h1",
          cwd: "/repo",
          path: filePath,
          resolved_path: filePath,
          language: "rust",
          content_kind: "text",
          mime_type: "text/plain",
          content: "fn main() {}\n",
          size_bytes: 13,
          truncated: false,
          etag: null,
          mtime_unix_ms: null,
          writable: true,
          line_ending: "lf",
          highlighted_lines: [],
          markdown_blocks: [],
        };
      },
      fetchBlobBytes: async () => new Uint8Array(),
      triggerBrowserUrlDownload: (url, filename) => {
        urlDownloads.push({ url, filename });
      },
      triggerBrowserBlobDownload: (blob, filename) => {
        void blob.text().then((text) => {
          blobDownloads.push({ text, type: blob.type, filename });
        });
      },
      showToast: (m) => toasts.push(m),
    };

    // 1. Direct URL uses browser URL download
    await mod.downloadMediaFile(
      { url: "https://example.com/demo.png", filename: "demo.png" },
      deps,
    );
    assert.equal(urlDownloads.length, 1);
    assert.equal(urlDownloads[0].url, "https://example.com/demo.png");

    // 2. Side-panel source file (url: null) fetches actual bytes via readWorkspaceFile
    const savedText = await mod.downloadMediaFile(
      { hostId: "h1", cwd: "/repo", path: "src/main.rs", url: null, filename: "src/main.rs" },
      deps,
    );
    assert.equal(savedText, "main.rs");
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(urlDownloads.length, 1, "must not pass raw workspace path to <a href>");
    assert.equal(blobDownloads.length, 1);
    assert.equal(blobDownloads[0].filename, "main.rs");
    assert.equal(blobDownloads[0].text, "fn main() {}\n");

    // 3. Binary workspace file decodes base64 cleanly
    await mod.downloadMediaFile(
      { hostId: "h1", cwd: "/repo", path: "icon.png", url: null, filename: "icon.png" },
      deps,
    );
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(blobDownloads.length, 2);
    assert.equal(blobDownloads[1].filename, "icon.png");
    assert.equal(blobDownloads[1].type, "image/png");
    assert.equal(toasts.length, 0);
  });

  it("enforces zero ad-hoc `<a download>` or `triggerTextDownload` bypasses outside the unified download SSOT", () => {
    const srcRoot = resolve(desktopRoot, "src");
    const allowedRelative = new Set([
      "lib/download-media.ts",
      "lib/media-utils.ts",
    ]);
    const violations: string[] = [];

    for (const fullPath of walkFiles(srcRoot)) {
      if (!fullPath.endsWith(".ts") && !fullPath.endsWith(".tsx")) continue;
      if (fullPath.endsWith(".test.ts")) continue;
      const rel = path.relative(srcRoot, fullPath).replaceAll("\\", "/");
      if (allowedRelative.has(rel)) continue;
      const source = readFileSync(fullPath, "utf8");
      if (/\btriggerTextDownload\b/.test(source)) {
        violations.push(`${rel}: references deprecated triggerTextDownload`);
      }
      if (/\.download\s*=/.test(source)) {
        violations.push(`${rel}: sets anchor .download directly instead of using download-media.ts`);
      }
      if (/\bdownloadBlobUrl\b/.test(source)) {
        violations.push(`${rel}: calls downloadBlobUrl directly instead of using download-media.ts`);
      }
    }

    assert.deepEqual(
      violations,
      [],
      `Found bypasses of the unified local Save-As module:\n${violations.join("\n")}`,
    );
  });
});
