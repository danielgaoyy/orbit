import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  canOfferCreateBranch,
  filterAndOrderBranches,
  formatWorktreeShortPath,
  validateLocalBranchDraft,
} from "./branch-picker.ts";
import type { GitBranchInfo } from "./ipc/types.ts";

function mkBranch(
  name: string,
  opts: Partial<GitBranchInfo> = {},
): GitBranchInfo {
  return {
    name,
    is_current: false,
    is_remote: false,
    ...opts,
  };
}

describe("branch-picker", () => {
  it("validates local git branch drafts consistently", () => {
    assert.deepEqual(validateLocalBranchDraft("   "), {
      valid: false,
      normalized: "",
      reason: "empty",
    });

    assert.deepEqual(validateLocalBranchDraft(" feat/footer-popovers "), {
      valid: true,
      normalized: "feat/footer-popovers",
    });

    assert.equal(validateLocalBranchDraft("feat foo").reason, "whitespace");
    assert.equal(validateLocalBranchDraft("feat\nfoo").reason, "whitespace");

    for (const invalid of [
      "-bad",
      "+bad",
      "/leading",
      "trailing/",
      "trailing.",
      "branch.lock",
      "group/.lock-sub",
      "feat/.hidden",
      "a..b",
      "a//b",
      "a@{0}",
      "a:b",
      "a~1",
      "a^1",
      "a?b",
      "a*b",
      "a[b",
      "a\\b",
      "@",
      "a/".repeat(130),
    ]) {
      const res = validateLocalBranchDraft(invalid);
      assert.equal(res.valid, false, `expected '${invalid}' to be rejected`);
      assert.equal(res.reason, "invalid_syntax");
    }
  });

  it("pins current branch when query is empty and ranks exact > prefix > substring", () => {
    const branches: GitBranchInfo[] = [
      mkBranch("hotfix/feat-bug"),
      mkBranch("main", { is_current: true }),
      mkBranch("feat/new-ui"),
      mkBranch("feat"),
    ];

    assert.deepEqual(
      filterAndOrderBranches(branches, "").map((b) => b.name),
      ["main", "hotfix/feat-bug", "feat/new-ui", "feat"],
    );

    assert.deepEqual(
      filterAndOrderBranches(branches, "FEAT").map((b) => b.name),
      ["feat", "feat/new-ui", "hotfix/feat-bug"],
    );
  });

  it("offers create-and-switch only when valid and not already existing", () => {
    const branches: GitBranchInfo[] = [
      mkBranch("main", { is_current: true }),
      mkBranch("feat/alpha"),
    ];

    assert.deepEqual(canOfferCreateBranch("", branches), {
      canCreate: false,
      normalizedName: "",
      exactMatchExists: false,
      invalidReason: undefined,
    });

    assert.deepEqual(canOfferCreateBranch("feat/alpha", branches), {
      canCreate: false,
      normalizedName: "feat/alpha",
      exactMatchExists: true,
      invalidReason: undefined,
    });

    assert.deepEqual(canOfferCreateBranch(" feat/beta ", branches), {
      canCreate: true,
      normalizedName: "feat/beta",
      exactMatchExists: false,
      invalidReason: undefined,
    });

    assert.deepEqual(canOfferCreateBranch("feat..beta", branches), {
      canCreate: false,
      normalizedName: "feat..beta",
      exactMatchExists: false,
      invalidReason: "invalid_syntax",
    });
  });

  it("formats long worktree paths down to parent + leaf", () => {
    assert.equal(formatWorktreeShortPath(""), "");
    assert.equal(formatWorktreeShortPath("/repo"), "/repo");
    assert.equal(formatWorktreeShortPath("/Users/jess/Code/orbit-wt"), "…/Code/orbit-wt");
    assert.equal(formatWorktreeShortPath("C:\\work\\repos\\wt-1"), "…/repos/wt-1");
  });
});
