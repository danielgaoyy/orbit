export type SlashCommandDialogRequest =
  | {
      readonly kind: "context";
      readonly hostId: string;
      readonly agentId: string;
    }
  | {
      readonly kind: "doctor";
      readonly hostId: string;
    }
  | {
      readonly kind: "arena";
      readonly hostId: string;
      readonly cwd: string;
      readonly initialPrompt: string;
    }
  | {
      readonly kind: "learn";
      readonly hostId: string;
      readonly cwd: string;
      readonly initialMarkdown?: string;
    };

export const SLASH_DIALOG_EVENT = "orbit:slash-command-dialog";
export const OPEN_COMPOSER_MODEL_PICKER_EVENT = "orbit:open-composer-model-picker";
export const OPEN_STAGE_REWIND_DIALOG_EVENT = "orbit:open-rewind-dialog";

export interface OpenStageRewindDialogDetail {
  readonly hostId: string;
  readonly agentId: string;
  readonly anchorSeq: number | null;
}

export function dispatchSlashCommandDialog(req: SlashCommandDialogRequest): void {
  if (typeof window === "undefined") return;
  window.dispatchEvent(new CustomEvent<SlashCommandDialogRequest>(SLASH_DIALOG_EVENT, { detail: req }));
}

export function dispatchOpenComposerModelPicker(): void {
  if (typeof window === "undefined") return;
  window.dispatchEvent(new CustomEvent(OPEN_COMPOSER_MODEL_PICKER_EVENT));
}

export function dispatchOpenStageRewindDialog(detail: OpenStageRewindDialogDetail): void {
  if (typeof window === "undefined") return;
  window.dispatchEvent(
    new CustomEvent<OpenStageRewindDialogDetail>(OPEN_STAGE_REWIND_DIALOG_EVENT, { detail }),
  );
}

/**
 * Pure zero-I/O helper matching Rust `suggest_verify_command_from_workspace_files`.
 * Returned string is strictly an inert UI suggestion requiring an explicit human click.
 */
export function suggestVerifyCommandFromWorkspaceFiles(
  files: readonly string[],
): string | null {
  const hasRoot = (target: string): boolean => {
    const lower = target.toLowerCase();
    return files.some((raw) => raw.trim().replace(/^\.\//, "").toLowerCase() === lower);
  };
  if (hasRoot("Cargo.toml")) return "cargo test";
  if (hasRoot("package.json")) {
    if (hasRoot("pnpm-lock.yaml")) return "pnpm test";
    if (hasRoot("bun.lock") || hasRoot("bun.lockb")) return "bun test";
    if (hasRoot("yarn.lock")) return "yarn test";
    return "npm test";
  }
  if (hasRoot("pyproject.toml") || hasRoot("pytest.ini")) return "pytest";
  if (hasRoot("go.mod")) return "go test ./...";
  return null;
}
