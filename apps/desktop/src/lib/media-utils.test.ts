import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  appendDownloadQueryParam,
  buildMediaVariantUrl,
  detectAttachmentModality,
  normalizeMediaPathInput,
  resolveRelativeMediaPath,
} from "./media-utils.ts";

describe("media-utils path normalization, relative resolution & download URLs", () => {
  it("normalizes file:// URIs (POSIX, localhost, Windows) and percent-encoded paths", () => {
    assert.equal(normalizeMediaPathInput("file:///tmp/my%20clip.mp4"), "/tmp/my clip.mp4");
    assert.equal(
      normalizeMediaPathInput("file://localhost/var/shots/ui%201.png"),
      "/var/shots/ui 1.png",
    );
    assert.equal(
      normalizeMediaPathInput("file:///C:/Users/alice/demo%201.mov"),
      "C:/Users/alice/demo 1.mov",
    );
    assert.equal(
      normalizeMediaPathInput("https://example.com/a%20b.png"),
      "https://example.com/a%20b.png",
    );
    assert.equal(
      normalizeMediaPathInput("data:image/png;base64,iVBORw0KGgo="),
      "data:image/png;base64,iVBORw0KGgo=",
    );
  });

  it("resolves relative markdown media paths against a markdown base file path cleanly", () => {
    assert.equal(
      resolveRelativeMediaPath("./shots/demo.png", "/repo/docs/guide.md"),
      "/repo/docs/shots/demo.png",
    );
    assert.equal(
      resolveRelativeMediaPath("../clips/out.mp4", "/repo/docs/guide.md"),
      "/repo/clips/out.mp4",
    );
    assert.equal(resolveRelativeMediaPath("/abs/pic.png", "/repo/docs/guide.md"), "/abs/pic.png");
    assert.equal(
      resolveRelativeMediaPath("file:///abs/a%20b.mp4", "/repo/docs/guide.md"),
      "/abs/a b.mp4",
    );
    assert.equal(
      resolveRelativeMediaPath("https://cdn.example.com/x.mp4", "/repo/docs/guide.md"),
      "https://cdn.example.com/x.mp4",
    );
    assert.equal(resolveRelativeMediaPath("shots/demo.png", null), "shots/demo.png");
  });

  it("appends download=1 idempotently to loopback /m/ media URLs without corrupting external or blob URLs", () => {
    assert.equal(
      appendDownloadQueryParam("http://127.0.0.1:54321/m/tok/tid/demo.mp4"),
      "http://127.0.0.1:54321/m/tok/tid/demo.mp4?download=1",
    );
    assert.equal(
      appendDownloadQueryParam("http://127.0.0.1:54321/m/tok/tid/demo.mp4?foo=1"),
      "http://127.0.0.1:54321/m/tok/tid/demo.mp4?foo=1&download=1",
    );
    assert.equal(
      appendDownloadQueryParam("http://127.0.0.1:54321/m/tok/tid/demo.mp4?download=1"),
      "http://127.0.0.1:54321/m/tok/tid/demo.mp4?download=1",
    );
    assert.equal(
      appendDownloadQueryParam("blob:http://localhost/abc-123"),
      "blob:http://localhost/abc-123",
    );
    assert.equal(
      appendDownloadQueryParam("https://cdn.example.com/video.mp4"),
      "https://cdn.example.com/video.mp4",
    );
  });

  it("detects expanded image and video extensions in parity with orbit-protocol", () => {
    assert.equal(detectAttachmentModality("diagram.svg"), "image");
    assert.equal(detectAttachmentModality("hero.avif"), "image");
    assert.equal(detectAttachmentModality("photo.heic"), "image");
    assert.equal(detectAttachmentModality("scan.tiff"), "image");
    assert.equal(detectAttachmentModality("capture.avi"), "video");
    assert.equal(detectAttachmentModality("demo.ogv"), "video");
  });

  it("builds loopback preview, poster, and fast-stream URLs while leaving external URLs untouched", () => {
    const base = "http://127.0.0.1:54321/m/tok/tid/overview.png";
    assert.equal(
      buildMediaVariantUrl(base, { kind: "image-preview", maxEdge: 1280, quality: 82 }),
      "http://127.0.0.1:54321/m/tok/tid/overview.png?preview=1&w=1280&q=82",
    );
    assert.equal(
      buildMediaVariantUrl(`${base}?r=2`, { kind: "video-poster", maxEdge: 960 }),
      "http://127.0.0.1:54321/m/tok/tid/overview.png?r=2&poster=1&w=960",
    );
    assert.equal(
      buildMediaVariantUrl(`${base}?preview=1&w=640`, { kind: "video-stream-preview" }),
      "http://127.0.0.1:54321/m/tok/tid/overview.png?stream=preview",
    );
    // Download strips preview/stream params so user always gets untouched original
    assert.equal(
      appendDownloadQueryParam(`${base}?preview=1&w=1280&q=82`),
      "http://127.0.0.1:54321/m/tok/tid/overview.png?download=1",
    );
    assert.equal(
      buildMediaVariantUrl("https://cdn.example.com/a.png", {
        kind: "image-preview",
        maxEdge: 1280,
      }),
      "https://cdn.example.com/a.png",
    );
    assert.equal(
      buildMediaVariantUrl("https://cdn.example.com/a.mp4", { kind: "video-poster" }),
      null,
    );
  });
});
