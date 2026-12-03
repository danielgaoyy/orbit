import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { AgentCardView, HostDetailView } from "./orbit-ipc.ts";
import {
  basenameOfProjectPath,
  formatTildeProjectPath,
  isAgentInGitRepo,
  isBareHomeDir,
  isPathProjectQuery,
  matchesProjectDirectory,
  normalizeProjectPath,
  scoreProjectMatch,
} from "./projects.ts";

describe("projects Windows & POSIX path helpers", () => {
  it("normalizes Windows drive, verbatim, and UNC paths cleanly", () => {
    assert.equal(normalizeProjectPath("C:\\Users\\alice\\workspace\\my-app\\"), "C:/Users/alice/workspace/my-app");
    assert.equal(normalizeProjectPath("c:\\"), "C:/");
    assert.equal(normalizeProjectPath("\\\\?\\C:\\Users\\alice\\my-app"), "C:/Users/alice/my-app");
    assert.equal(normalizeProjectPath("\\\\server\\share\\repo\\"), "//server/share/repo");
    assert.equal(normalizeProjectPath("\\\\?\\UNC\\server\\share\\repo"), "//server/share/repo");
    assert.equal(basenameOfProjectPath("C:\\Users\\alice\\workspace\\my-app"), "my-app");
    assert.equal(basenameOfProjectPath("C:\\"), "C:/");
    assert.equal(formatTildeProjectPath("C:\\Users\\alice\\workspace\\my-app"), "~/workspace/my-app");
    assert.equal(isBareHomeDir("C:\\"), true);
    assert.equal(isBareHomeDir("C:\\Users\\alice"), true);
    assert.equal(isBareHomeDir("C:\\Users\\alice\\workspace"), false);
    assert.equal(
      matchesProjectDirectory(
        ["C:\\Users\\alice\\workspace\\my-app"],
        "C:\\Users\\alice\\.orbit\\worktrees\\my-app-feat",
      ),
      true,
    );
  });

  it("matches backslash path queries and guards bare Windows drive roots in git checks", () => {
    assert.equal(isPathProjectQuery("Users\\alice\\my-app"), true);
    assert.notEqual(
      scoreProjectMatch(
        { name: "my-app", path: "C:\\Users\\alice\\workspace\\my-app" },
        "workspace\\my-app",
      ),
      null,
    );

    const agent = {
      agent_id: "ag_1",
      workspace_id: "ws_1",
      cwd: "C:\\Users\\alice\\scratch",
    } as unknown as AgentCardView;
    const bareDriveDetail = {
      workspaces: [],
      discovered_projects: [{ path: "C:\\", name: "C", is_git_repo: true }],
    } as unknown as HostDetailView;
    assert.equal(isAgentInGitRepo("h1", agent, bareDriveDetail, null), false);

    const repoDetail = {
      workspaces: [],
      discovered_projects: [{ path: "C:\\Users\\alice\\scratch", name: "scratch", is_git_repo: true }],
    } as unknown as HostDetailView;
    assert.equal(isAgentInGitRepo("h1", agent, repoDetail, null), true);
  });
});
