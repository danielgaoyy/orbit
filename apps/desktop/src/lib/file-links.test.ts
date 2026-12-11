import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { resolveUniqueCrossHostFileTarget, type CrossHostRootEntry } from "./file-links.ts";

describe("resolveUniqueCrossHostFileTarget", () => {
  const hostEntries: CrossHostRootEntry[] = [
    {
      hostId: "host-linux",
      roots: ["/home/ec2-user/Code", "/home/ec2-user/Code/orbit", "/tmp/shared"],
    },
    {
      hostId: "host-mac",
      roots: ["/Users/alice/projects/client", "/tmp/shared"],
    },
    {
      hostId: "host-win",
      roots: ["C:\\Users\\bob\\work\\app"],
    },
  ];

  it("matches unique host and picks longest nested root on that host", () => {
    const res = resolveUniqueCrossHostFileTarget(
      "/home/ec2-user/Code/orbit/crates/orbit-daemon/src/git.rs",
      hostEntries,
      "host-mac",
    );
    assert.deepEqual(res, {
      hostId: "host-linux",
      cwd: "/home/ec2-user/Code/orbit",
      path: "/home/ec2-user/Code/orbit/crates/orbit-daemon/src/git.rs",
    });
  });

  it("returns null when the current excluded host would be the only match", () => {
    const res = resolveUniqueCrossHostFileTarget(
      "/Users/alice/projects/client/src/index.ts",
      hostEntries,
      "host-mac",
    );
    assert.equal(res, null);
  });

  it("rejects ambiguous paths present under roots of multiple hosts", () => {
    const res = resolveUniqueCrossHostFileTarget("/tmp/shared/notes.txt", hostEntries);
    assert.equal(res, null);
  });

  it("normalizes Windows backslashes and matches case-insensitively", () => {
    const res = resolveUniqueCrossHostFileTarget(
      "c:/Users/bob/work/app/src\\main.ts",
      hostEntries,
      "host-linux",
    );
    assert.deepEqual(res, {
      hostId: "host-win",
      cwd: "C:/Users/bob/work/app",
      path: "c:/Users/bob/work/app/src/main.ts",
    });
  });

  it("rejects shallow filesystem roots, parent traversal, tilde paths, and relative paths", () => {
    const shallowEntries: CrossHostRootEntry[] = [
      { hostId: "host-mac", roots: ["/Users", "/home", "C:/", "/"] },
    ];
    assert.equal(
      resolveUniqueCrossHostFileTarget("/Users/alice/secret.txt", shallowEntries),
      null,
    );
    assert.equal(
      resolveUniqueCrossHostFileTarget("/home/ec2-user/Code/orbit/../secret.txt", hostEntries),
      null,
    );
    assert.equal(
      resolveUniqueCrossHostFileTarget("~/Code/orbit/README.md", hostEntries),
      null,
    );
    assert.equal(
      resolveUniqueCrossHostFileTarget("src/lib/file-links.ts", hostEntries),
      null,
    );
  });
});
