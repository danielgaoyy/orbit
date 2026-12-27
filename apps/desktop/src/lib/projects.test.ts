import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { AgentCardView, ClientProjectView, FleetSidebarView, HostDetailView } from "./orbit-ipc.ts";
import {
  basenameOfProjectPath,
  formatTildeProjectPath,
  isAgentInGitRepo,
  isBareHomeDir,
  isHiddenEmptyProjectPath,
  isPathProjectQuery,
  matchesProjectDirectory,
  normalizeProjectPath,
  pickFallbackDraftProjectCwd,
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

  it("skips hidden empty projects when picking fallback draft cwds to prevent sidebar resurrection", () => {
    const hidden = {
      "h1::/Users/jess/Code/deleted-repo": true,
    };
    const detail = {
      agents: [],
      workspaces: [
        {
          workspace_id: "ws_old_default",
          cwd: "/Users/jess/Code/deleted-repo",
          project_root: "/Users/jess/Code/deleted-repo",
          is_curated: false,
          is_worktree: false,
          background: false,
          archived_at: null,
        },
      ],
      discovered_projects: [
        { path: "/Users/jess/Code/deleted-repo", name: "deleted-repo", is_git_repo: true },
        { path: "/Users/jess/Code/active-repo", name: "active-repo", is_git_repo: true },
      ],
    } as unknown as HostDetailView;

    assert.equal(
      isHiddenEmptyProjectPath("h1", "/Users/jess/Code/deleted-repo", hidden, [], detail),
      true,
    );
    assert.equal(
      isHiddenEmptyProjectPath(
        "h1",
        "/Users/jess/Code/deleted-repo/packages/web",
        hidden,
        [],
        detail,
      ),
      true,
    );

    // Pinned project with the same directory is never treated as hidden-empty.
    const pinned: ClientProjectView[] = [
      {
        project_id: "h1::/Users/jess/Code/deleted-repo",
        host_id: "h1",
        name: "deleted-repo",
        directories: ["/Users/jess/Code/deleted-repo"],
        updated_at_ms: 100,
      },
    ];
    assert.equal(
      isHiddenEmptyProjectPath("h1", "/Users/jess/Code/deleted-repo", hidden, pinned, detail),
      false,
    );

    // Fallback draft picker skips `/Users/jess/Code/deleted-repo` (even when passed as preferredCwd
    // or listed first in `workspaces` / `discovered_projects`) and picks the next non-hidden repo.
    const picked = pickFallbackDraftProjectCwd({
      hostId: "h1",
      preferredCwd: "/Users/jess/Code/deleted-repo",
      sidebarView: { projects: [] } as unknown as FleetSidebarView,
      detail,
      hiddenProjectKeys: hidden,
      pinnedProjects: [],
    });
    assert.equal(picked, "/Users/jess/Code/active-repo");

    // When all discovered projects are hidden, falls back cleanly to "~" instead of resurrecting.
    const allHidden = {
      "h1::/Users/jess/Code/deleted-repo": true,
      "h1::/Users/jess/Code/active-repo": true,
    };
    assert.equal(
      pickFallbackDraftProjectCwd({
        hostId: "h1",
        preferredCwd: "",
        sidebarView: { projects: [] } as unknown as FleetSidebarView,
        detail,
        hiddenProjectKeys: allHidden,
        pinnedProjects: [],
      }),
      "~",
    );
  });
});
