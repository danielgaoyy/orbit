import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { createServer, type ViteDevServer } from "vite";
import { preferenceDefaults } from "./preference-defaults.ts";

let server: ViteDevServer;

before(async () => {
  server = await createServer({
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true, include: [] },
  });
});

after(async () => {
  await server?.close();
});

describe("draft worktree defaults and per-draft Composer override isolation", () => {
  it("defaults Desktop new sessions to Local (false), aligned with Rust UI prefs and mobile clients", () => {
    assert.equal(preferenceDefaults.draftUseWorktree, false);
  });

  it("keeps Composer Worktree selection scoped to the current draft without mutating global Settings default", async () => {
    const storeMod = await server.ssrLoadModule("/src/state/orbit-store.ts");
    const ipcMod = await server.ssrLoadModule("/src/lib/orbit-ipc.ts");
    const { getOrbitState, orbitActions } = storeMod;
    const { orbitIpc } = ipcMod;

    const origUpdateUiPrefs = orbitIpc.updateUiPreferences;
    const origSyncDraft = orbitIpc.syncComposerDraft;
    const origRefreshGit = orbitIpc.getGitStatus;
    const origInspectGit = orbitIpc.inspectGitRepos;
    const origListFiles = orbitIpc.listWorkspaceFiles;
    const uiPrefPatches: Array<Record<string, unknown>> = [];

    orbitIpc.updateUiPreferences = async (patch: Record<string, unknown>) => {
      uiPrefPatches.push(patch);
      return null;
    };
    orbitIpc.syncComposerDraft = async () => null;
    orbitIpc.getGitStatus = async () => null;
    orbitIpc.inspectGitRepos = async () => null;
    orbitIpc.listWorkspaceFiles = async () => [];

    try {
      // Ensure baseline global default is Local (false).
      orbitActions.setWorktreePrefs({ defaultUseWorktree: false });
      uiPrefPatches.length = 0;

      assert.equal(getOrbitState().draftUseWorktree, false);
      assert.equal(getOrbitState().draftUseWorktreeOverride, null);

      // Selecting Worktree in Composer Hero Header MUST only set per-draft override
      // and MUST NOT mutate global `draftUseWorktree` or push `default_use_worktree: true`.
      orbitActions.setDraftConfig({ useWorktree: true, worktreeBranch: "", worktreeRepoPath: null });
      assert.equal(getOrbitState().draftUseWorktree, false);
      assert.equal(getOrbitState().draftUseWorktreeOverride, true);
      assert.equal(
        uiPrefPatches.some((p) => "default_use_worktree" in p),
        false,
        "Composer per-draft worktree toggle must not overwrite global synced default_use_worktree",
      );

      // Switching project directory resets the per-draft override back to Local default.
      orbitActions.setSelectedWorkspaceCwd("/repo-other");
      assert.equal(getOrbitState().draftUseWorktreeOverride, null);
      assert.equal(getOrbitState().draftUseWorktree, false);

      // Explicitly opting in via Settings updates global default AND syncs `default_use_worktree: true`.
      orbitActions.setWorktreePrefs({ defaultUseWorktree: true });
      assert.equal(getOrbitState().draftUseWorktree, true);
      assert.equal(getOrbitState().draftUseWorktreeOverride, null);
      assert.equal(
        uiPrefPatches.some((p) => p.default_use_worktree === true),
        true,
        "Settings toggle must persist and sync default_use_worktree",
      );

      // Restoring Local default via Settings resets cleanly.
      orbitActions.setWorktreePrefs({ defaultUseWorktree: false });
      assert.equal(getOrbitState().draftUseWorktree, false);
      assert.equal(getOrbitState().draftUseWorktreeOverride, null);
    } finally {
      orbitIpc.updateUiPreferences = origUpdateUiPrefs;
      orbitIpc.syncComposerDraft = origSyncDraft;
      orbitIpc.getGitStatus = origRefreshGit;
      orbitIpc.inspectGitRepos = origInspectGit;
      orbitIpc.listWorkspaceFiles = origListFiles;
    }
  });
});
