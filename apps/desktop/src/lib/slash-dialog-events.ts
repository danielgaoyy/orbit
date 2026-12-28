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
