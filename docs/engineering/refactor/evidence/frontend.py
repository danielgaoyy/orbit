"""Compare two prebuilt worktrees. Run with BASELINE CANDIDATE NEW_OUTPUT_DIRECTORY."""

import gzip
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys


def size(files):
    assets = [path.read_bytes() for path in files]
    if not assets:
        raise ValueError("Expected production assets")
    return {
        "files": len(assets),
        "bytes": sum(map(len, assets)),
        "gzip": sum(len(gzip.compress(asset, compresslevel=9, mtime=0)) for asset in assets),
    }


def measure(root):
    for app in ("desktop", "web"):
        dist = root / "apps" / app / "dist"
        html = (dist / "index.html").read_text()
        entries = re.findall(r'(?:src|href)="(/assets/[^"]+\.js)"', html)
        print(app, "HTML entry and preloads", size(dist / path[1:] for path in set(entries)))
        print(app, "all JS", size(dist.rglob("*.js")))
        if app == "web":
            print(app, "WASM", size(dist.rglob("*.wasm")))


def prepare_capture(root, output):
    # Run the same fixture against both dists, leaving tracked showcase assets untouched.
    script = root / "apps/desktop/scripts/capture-showcase-screenshots.mjs"
    source = script.read_text()
    for old, new in (
        ('const DESKTOP_DIR = path.resolve(__dirname, "..");', "const DESKTOP_DIR = process.argv[2];"),
        ('const DOCS_ASSETS_DIR = path.join(REPO_ROOT, "docs", "assets");',
         "const DOCS_ASSETS_DIR = process.argv[3];"),
        ("const WORKSPACE_VERSION = readWorkspaceVersion();", 'const WORKSPACE_VERSION = "0.15.26";'),
        ("const now = Date.now();", "const now = 1797336000000;"),
        ("source: buildShowcaseFixture(theme),",
         r'source: "Date.now = () => 1797336000000;\n" + buildShowcaseFixture(theme),'),
        # Sample looping indicators at the same phase, without masking their pixels.
        ('const bodyText = document.body?.innerText || "";', """
        for (const animation of document.getAnimations()) {
          if (animation.effect?.getTiming().iterations === Infinity) {
            animation.pause();
            animation.currentTime = 0;
          }
        }
        await new Promise(resolve => requestAnimationFrame(resolve));
        const bodyText = document.body?.innerText || "";
        """),
        ("if (!summary || summary.hasErrorBoundary || summary.len < 500)",
         'if (!summary || summary.hasErrorBoundary || summary.len < 500 || !summary.hasPersonalAgent '
         '|| !summary.hasBriefing || !summary.hasPlan || summary.isDark !== (theme === "dark"))'),
    ):
        if source.count(old) != 1:
            raise ValueError(f"Review changes to {script} before substituting {old!r}")
        source = source.replace(old, new)
    # The temporary script runs outside the source tree.
    chrome = script.with_name("chrome.mjs")
    source = source.replace('from "./chrome.mjs"', f'from "{chrome.as_uri()}"')
    harness = output / "capture.mjs"
    harness.write_text(source)
    return harness


if __name__ == "__main__":
    baseline, candidate, output = map(Path.resolve, map(Path, sys.argv[1:]))
    output.mkdir(parents=True)
    harness = prepare_capture(candidate, output)
    for label, root in (("before", baseline), ("after", candidate), ("repeat", candidate)):
        if label != "repeat":
            print(label, subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip())
            measure(root)
            sys.stdout.flush()
        subprocess.run(
            ["node", harness, root / "apps/desktop", output / label],
            env={**os.environ, "TZ": "UTC"}, check=True,
        )
    for theme in ("dark", "light"):
        name = f"orbit-desktop-{theme}.png"
        hashes = [
            hashlib.sha256((output / label / name).read_bytes()).hexdigest()
            for label in ("before", "after", "repeat")
        ]
        print(theme, *hashes)
        if len(set(hashes)) != 1:
            raise SystemExit(f"Inspect the {theme} PNGs in {output}")
