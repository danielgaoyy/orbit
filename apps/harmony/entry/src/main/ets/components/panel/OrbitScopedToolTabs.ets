import { common } from '@kit.AbilityKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import {
  ComposerAttachmentItem,
  PromptBadgeDto,
  RichBlockDto,
  SideQuestionStepDto,
  basenameOfPath,
  formatProviderLabel
} from '../../model/OrbitTypes';
import {
  OrbitHarmonyStore,
  OrbitScopedSideQuestionState,
  OrbitSideQuestionEntryItem
} from '../../model/OrbitHarmonyStore';
import { orbitLogWarn } from '../../model/OrbitLogger';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitSidePanelTab } from '../../model/stores/OrbitSidePanelStore';
import { OrbitSideQuestionStore } from '../../model/stores/OrbitSideQuestionStore';
import {
  OrbitRichBlockModel,
  deriveRichBlockKey
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitComposerArea,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextSubhead,
  resolveSemanticFileSymbol
} from '../../theme/OrbitTokens';
import {
  OrbitCopyIconButton,
  OrbitDisclosureChevron,
  OrbitIcon,
  OrbitMenuActionRow,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { shouldSubmitOnComposerEnterKey } from '../composer/ComposerDispatchLogic';
import {
  ModelPickerSheet,
  OrbitProviderBrandIcon,
  localizedShortEffortResource
} from '../composer/ModelPickerSheet';
import { resolveComposerOuterBottomPaddingVp } from '../composer/OmniComposer';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { RichMarkdownView } from '../stage/RichMarkdownView';
import { StagePromptBubble } from '../stage/StagePromptBubble';

export {
  OrbitScopedFileViewerTabView,
  OrbitScopedFilesTabView,
  OrbitScopedGitTabView
} from './OrbitScopedGitAndFilesTabs';
export {
  OrbitScopedBoardTabView,
  OrbitScopedTerminalTabView
} from './OrbitScopedTerminalAndBoardTabs';
export { WorktreeHandoffSheet } from '../sheets/WorktreeHandoffSheet';
export { WorkspaceScriptsSheet } from '../sheets/WorkspaceScriptsSheet';
export { CreateWorkspaceV2Sheet } from '../sheets/CreateWorkspaceV2Sheet';
export { RenameWorkspaceSheet } from '../sheets/RenameWorkspaceSheet';

const DEFERRED_POPUP_AFTER_KEYBOARD_MS: number = 180;

const SIDE_ANSWER_COPY_HIT_REGION: Rectangle = {
  x: -6,
  y: -6,
  width: OrbitTokens.HIT_COMPACT,
  height: OrbitTokens.HIT_COMPACT
};

interface SideModelTriggerSnapshot {
  provider: string;
  modelId: string;
  modelLabel: string;
  effortSlug: string;
  effortLabel: string;
  effortShortLabel: ResourceStr;
  hasEffort: boolean;
  pillLabel: string;
  supportsFastMode: boolean;
}

function buildPromptBadgesForSideAttachments(items: ComposerAttachmentItem[]): PromptBadgeDto[] {
  if (items.length === 0) {
    return [];
  }
  const out: PromptBadgeDto[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const att = items[i];
    out.push({
      kind: att.isImage ? 'image' : 'file',
      label: att.filename,
      path: att.path
    });
  }
  return out;
}

function stepListsEqual(a: SideQuestionStepDto[], b: SideQuestionStepDto[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i += 1) {
    if (
      a[i].step_id !== b[i].step_id ||
      a[i].status !== b[i].status ||
      a[i].label !== b[i].label ||
      (a[i].detail ?? '') !== (b[i].detail ?? '')
    ) {
      return false;
    }
  }
  return true;
}

function stringListsEqual(a: string[], b: string[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

function attachmentListsEqual(a: ComposerAttachmentItem[], b: ComposerAttachmentItem[]): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i += 1) {
    if (a[i].id !== b[i].id || a[i].path !== b[i].path) {
      return false;
    }
  }
  return true;
}

/**
 * Reactive `@ObservedV2` entry view model reconciled in place by `entry.id`.
 * Mirrors `OrbitTimelineItemModel` on Main Stage so ArkUI V2 `Repeat` updates streamed answer
 * tokens, thinking deltas, tool steps, and terminal status immediately with zero node teardown.
 */
@ObservedV2
class OrbitSideQuestionEntryVm {
  readonly id: string;
  @Trace question: string = '';
  @Trace answer: string = '';
  @Trace thinking: string = '';
  @Trace error: string = '';
  @Trace streaming: boolean = false;
  @Trace cancelled: boolean = false;
  @Trace strategy: string = '';
  @Trace provider: string = '';
  @Trace model: string | null = null;
  @Trace steps: SideQuestionStepDto[] = [];
  @Trace writeBlocks: string[] = [];
  @Trace attachments: ComposerAttachmentItem[] = [];
  @Trace promptBadges: PromptBadgeDto[] = [];

  constructor(src: OrbitSideQuestionEntryItem) {
    this.id = src.id;
    this.syncFrom(src);
  }

  public syncFrom(src: OrbitSideQuestionEntryItem): void {
    if (this.question !== src.question) {
      this.question = src.question;
    }
    if (this.answer !== src.answer) {
      this.answer = src.answer;
    }
    if (this.thinking !== src.thinking) {
      this.thinking = src.thinking;
    }
    if (this.error !== src.error) {
      this.error = src.error;
    }
    if (this.streaming !== src.streaming) {
      this.streaming = src.streaming;
    }
    if (this.cancelled !== src.cancelled) {
      this.cancelled = src.cancelled;
    }
    if (this.strategy !== src.strategy) {
      this.strategy = src.strategy;
    }
    if (this.provider !== src.provider) {
      this.provider = src.provider;
    }
    if (this.model !== src.model) {
      this.model = src.model;
    }
    if (!stepListsEqual(this.steps, src.steps)) {
      this.steps = src.steps.slice();
    }
    if (!stringListsEqual(this.writeBlocks, src.writeBlocks)) {
      this.writeBlocks = src.writeBlocks.slice();
    }
    if (!attachmentListsEqual(this.attachments, src.attachments)) {
      this.attachments = src.attachments.slice();
      this.promptBadges = buildPromptBadgesForSideAttachments(src.attachments);
    }
  }
}

/**
 * Leaf rich Markdown answer renderer for `/btw` that reuses the exact Main Stage `RichMarkdownView`
 * and caches parsed `OrbitRichBlockModel[]` per answer text so unrelated parent updates never
 * re-run Markdown parsing over N-API.
 */
@ComponentV2
struct SideQuestionRichAnswerView {
  @Param @Require answerText: string;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param isStreaming: boolean = false;
  @Param inSheet: boolean = false;

  @Local private parsedBlocks: OrbitRichBlockModel[] = [];
  private lastParsedSource: string = '';
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.syncParsedBlocks();
  }

  aboutToReuse(): void {
    this.syncParsedBlocks();
  }

  @Monitor('answerText')
  onAnswerTextChanged(_mon: IMonitor): void {
    this.syncParsedBlocks();
  }

  private syncParsedBlocks(): void {
    const source = this.answerText;
    if (source === this.lastParsedSource) {
      return;
    }
    this.lastParsedSource = source;
    if (source.trim().length === 0) {
      this.parsedBlocks = [];
      return;
    }
    const dtoBlocks: RichBlockDto[] = this.store.parseMarkdownBlocksForPreview(source);
    const models: OrbitRichBlockModel[] = [];
    for (let i = 0; i < dtoBlocks.length; i += 1) {
      models.push(new OrbitRichBlockModel(deriveRichBlockKey(dtoBlocks[i], i), dtoBlocks[i]));
    }
    this.parsedBlocks = models;
  }

  build() {
    Column({ space: 0 }) {
      RichMarkdownView({
        modelBlocks: this.parsedBlocks,
        fallbackText: this.answerText,
        hostId: this.hostId,
        cwd: this.cwd,
        isStreaming: this.isStreaming,
        inSheet: this.inSheet
      })

      if (!this.isStreaming && this.answerText.trim().length > 0) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          OrbitCopyIconButton({
            content: this.answerText,
            toastLabel: $r('app.string.stage_copied_reply'),
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.CONTROL_SM,
            minHitSize: OrbitTokens.HIT_COMPACT,
            hitRegion: SIDE_ANSWER_COPY_HIT_REGION,
            iconSize: 14,
            iconColor: ORBIT_COLOR.fgMuted
          })
            .responseRegion(SIDE_ANSWER_COPY_HIT_REGION)
        }
        .width('100%')
        .padding({ top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * Collapsible Main-Stage-styled thinking & read-only tool step trace row for `/btw`.
 */
@ComponentV2
struct SideQuestionTraceRow {
  @Param @Require entry: OrbitSideQuestionEntryVm;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Local private manualOpen: boolean | null = null;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get hasTrace(): boolean {
    return this.entry.steps.length > 0 || this.entry.thinking.trim().length > 0;
  }

  @Computed
  get isRunningTrace(): boolean {
    return this.entry.streaming && this.entry.answer.trim().length === 0;
  }

  @Computed
  get isExpanded(): boolean {
    return this.manualOpen !== null ? this.manualOpen : this.isRunningTrace;
  }

  private stepStatusSymbol(status: string): Resource {
    if (status === 'blocked') {
      return $r('sys.symbol.exclamationmark_triangle');
    }
    if (status === 'failed') {
      return $r('sys.symbol.xmark_circle');
    }
    return $r('sys.symbol.smallcircle_filled_circle');
  }

  private stepStatusColor(status: string): ResourceColor {
    if (status === 'blocked') {
      return ORBIT_COLOR.statusWarning;
    }
    if (status === 'failed') {
      return ORBIT_COLOR.statusDanger;
    }
    return ORBIT_COLOR.fgMuted;
  }

  @Computed
  get activeStepLabel(): string {
    for (let i = this.entry.steps.length - 1; i >= 0; i -= 1) {
      if (this.entry.steps[i].status === 'running') {
        return this.entry.steps[i].label;
      }
    }
    return '';
  }

  build() {
    if (this.hasTrace) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.isRunningTrace) {
            OrbitSpinner({ spinnerSize: 12, tone: 'muted' })
          } else {
            OrbitIcon({
              icon: OrbitGlyph.BRAIN,
              iconSize: 13,
              iconColor: ORBIT_COLOR.fgMuted
            })
              .accessibilityLevel('no')
          }

          if (this.isRunningTrace && this.activeStepLabel.length > 0) {
            Text(this.activeStepLabel)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
          } else if (this.isRunningTrace) {
            Text($r('app.string.stage_thinking_active'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .flexShrink(1)
          } else {
            Text($r('app.string.stage_thought_about_it'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
              .maxLines(1)
              .flexShrink(1)
          }

          if (this.entry.steps.length > 0) {
            Text(`· ${this.entry.steps.length}`)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .flexShrink(0)
          }

          OrbitDisclosureChevron({
            expanded: this.isExpanded,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
        .padding({
          left: OrbitTokens.SPACE_XS,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
        .alignItems(VerticalAlign.Center)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityStateDescription(
          this.isExpanded
            ? $r('app.string.a11y_state_expanded')
            : $r('app.string.a11y_state_collapsed')
        )
        .onClick((): void => {
          this.manualOpen = !this.isExpanded;
          this.store.triggerHapticPreset('selection');
        })

        if (this.isExpanded) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (this.entry.thinking.trim().length > 0) {
              Text(
                this.entry.thinking.trim().length > 1600
                  ? `${this.entry.thinking.trim().substring(0, 1600)}…`
                  : this.entry.thinking.trim()
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .width('100%')
            }

            if (this.entry.steps.length > 0) {
              ForEach(
                this.entry.steps,
                (step: SideQuestionStepDto): void => {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Stack({ alignContent: Alignment.Center }) {
                      if (step.status === 'running') {
                        OrbitSpinner({ spinnerSize: 11, tone: 'muted' })
                      } else {
                        SymbolGlyph(this.stepStatusSymbol(step.status))
                          .fontSize(12)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.stepStatusColor(step.status)])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      }
                    }
                    .width(14)
                    .height(14)
                    .flexShrink(0)

                    Text(step.label)
                      .attributeModifier(orbitTextMeta(this.stepStatusColor(step.status)))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: 24 })
                  .alignItems(VerticalAlign.Center)
                  .onClick((): void => {
                    const p = step.path !== undefined && step.path !== null ? step.path.trim() : '';
                    if (p.length > 0 && this.hostId.length > 0) {
                      this.store.openFileExplorerScoped(this.hostId, this.cwd, p);
                      this.store.triggerHapticPreset('selection');
                    }
                  })
                },
                (step: SideQuestionStepDto, idx: number): string =>
                  `${step.step_id.length > 0 ? step.step_id : `step_${idx}`}_${step.status}_${step.label}`
              )
            }
          }
          .width('100%')
          .padding({ left: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
          .border({ width: { left: 2 }, color: ORBIT_COLOR.hairline })
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }
}

/**
 * Single Main-Stage-parity `/btw` turn row observing its `@ObservedV2` view model directly.
 */
@ComponentV2
struct SideQuestionEntryRow {
  @Param @Require entry: OrbitSideQuestionEntryVm;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param inSheet: boolean = false;
  @Event onPromoteToEdit: () => void = (): void => {};

  build() {
    Column({ space: OrbitTokens.SPACE_MD }) {
      // Exact Main Stage user prompt bubble (with image thumbnails & file chips)
      StagePromptBubble({
        displayText: this.entry.question,
        badges: this.entry.promptBadges,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd,
        showActions: true,
        canRewind: false
      })

      // Collapsible thinking + read-only tool steps trace
      SideQuestionTraceRow({
        entry: this.entry,
        hostId: this.hostId,
        cwd: this.cwd
      })

      if (this.entry.error.length > 0) {
        Text(this.entry.error)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .backgroundColor(ORBIT_COLOR.statusDangerSoft)
          .borderRadius(OrbitTokens.RADIUS_MD)
      }

      if (this.entry.answer.length > 0 || this.entry.streaming) {
        if (
          this.entry.streaming &&
          this.entry.answer.length === 0 &&
          this.entry.steps.length === 0 &&
          this.entry.thinking.trim().length === 0
        ) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            OrbitSpinner({ spinnerSize: 13, tone: 'muted' })
            Text($r('app.string.sideQuestion_thinkingLabel'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        } else if (this.entry.answer.length > 0) {
          SideQuestionRichAnswerView({
            answerText: this.entry.answer,
            hostId: this.hostId,
            cwd: this.cwd,
            isStreaming: this.entry.streaming,
            inSheet: this.inSheet
          })
        }
      }

      if (this.entry.writeBlocks.length > 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Text(this.entry.writeBlocks.join(' · '))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
            .width('100%')
          Button($r('app.string.sideQuestion_promoteToEdit'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
            )
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .onClick((): void => {
              this.onPromoteToEdit();
            })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_MD)
        .backgroundColor(ORBIT_COLOR.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .alignItems(HorizontalAlign.Start)
      }

      if (this.entry.cancelled) {
        Text($r('app.string.sideQuestion_stoppedLabel'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .width('100%')
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * Unified Scoped Side Question (`/btw`) tab (`kind === 'side_question'`).
 * - Full Main-Stage & Desktop parity:
 *   - Reuses `StagePromptBubble`, collapsible thinking/steps trace, and `RichMarkdownView`.
 *   - Reuses the exact Main Stage Orbital Quiet Precision docked Composer card (`OrbitTheme.dockedCard`)
 *     including the bottom-left `+` attachment popover (Photos, Camera, Files, HarmonyOS `PasteButton`),
 *     horizontal attachment thumbnail/chip strip, interactive Provider + Model + Thinking Effort
 *     `ModelPickerSheet`, conditional Fast Mode bolt toggle, and Send / Stop circular action button.
 *   - Reconciles entries into `@ObservedV2 OrbitSideQuestionEntryVm` instances so live streamed tokens
 *     and terminal completions render immediately at 60fps without stale `Repeat` caching.
 */
@ComponentV2
export struct OrbitScopedSideQuestionTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private sideQuestionStore: OrbitSideQuestionStore = orbitRuntime().sideQuestionStore;
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private entryVms: OrbitSideQuestionEntryVm[] = [];
  @Local private showAttachmentPopover: boolean = false;
  @Local private showModelPickerPopup: boolean = false;

  private readonly listScroller: Scroller = new Scroller();
  private readonly attachmentHScroller: Scroller = new Scroller();
  private readonly entryVmById: Map<string, OrbitSideQuestionEntryVm> =
    new Map<string, OrbitSideQuestionEntryVm>();
  private deferredPopupTimerId: number = -1;
  private lastScrollEntryCount: number = 0;
  private lastStreamAnswerLen: number = 0;
  private userScrolledAway: boolean = false;

  aboutToAppear(): void {
    this.syncSideThreadForScope();
    this.reconcileEntryVms(true);
  }

  aboutToDisappear(): void {
    this.clearDeferredPopupTimer();
    this.showAttachmentPopover = false;
    this.showModelPickerPopup = false;
    this.store.shellStore.setTextInputFocused(false);
  }

  @Monitor('tab', 'scopeKey')
  onScopeChanged(): void {
    this.clearDeferredPopupTimer();
    this.showAttachmentPopover = false;
    this.showModelPickerPopup = false;
    this.userScrolledAway = false;
    this.syncSideThreadForScope();
    this.reconcileEntryVms(true);
  }

  @Monitor('sideQuestionStore.revision')
  onSideQuestionRevisionChanged(_mon: IMonitor): void {
    this.reconcileEntryVms(false);
  }

  private clearDeferredPopupTimer(): void {
    if (this.deferredPopupTimerId !== -1) {
      clearTimeout(this.deferredPopupTimerId);
      this.deferredPopupTimerId = -1;
    }
  }

  private runAfterKeyboardDismiss(action: () => void): void {
    this.clearDeferredPopupTimer();
    const keyboardOpen = this.store.keyboardHeightVp > 0;
    dismissHarmonyKeyboard(this.getUIContext());
    if (!keyboardOpen) {
      action();
      return;
    }
    this.deferredPopupTimerId = setTimeout((): void => {
      this.deferredPopupTimerId = -1;
      action();
    }, DEFERRED_POPUP_AFTER_KEYBOARD_MS);
  }

  private syncSideThreadForScope(): void {
    this.store.hydrateAndWarmScopedSideQuestion(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? ''
    );
  }

  private reconcileEntryVms(resetScrollTracking: boolean): void {
    const entries = this.sideState.entries;
    const nextList: OrbitSideQuestionEntryVm[] = [];
    const seenIds: Set<string> = new Set<string>();
    let structureChanged = entries.length !== this.entryVms.length;
    for (let i = 0; i < entries.length; i += 1) {
      const src = entries[i];
      seenIds.add(src.id);
      let vm = this.entryVmById.get(src.id);
      if (vm === undefined) {
        vm = new OrbitSideQuestionEntryVm(src);
        this.entryVmById.set(src.id, vm);
        structureChanged = true;
      } else {
        vm.syncFrom(src);
      }
      if (!structureChanged && (i >= this.entryVms.length || this.entryVms[i].id !== vm.id)) {
        structureChanged = true;
      }
      nextList.push(vm);
    }
    const staleIds: string[] = [];
    this.entryVmById.forEach((_val: OrbitSideQuestionEntryVm, id: string): void => {
      if (!seenIds.has(id)) {
        staleIds.push(id);
      }
    });
    for (let i = 0; i < staleIds.length; i += 1) {
      this.entryVmById.delete(staleIds[i]);
    }
    if (structureChanged) {
      this.entryVms = nextList;
    }

    const nextCount = entries.length;
    const lastAnswerLen = nextCount > 0 ? entries[nextCount - 1].answer.length : 0;
    if (resetScrollTracking) {
      this.lastScrollEntryCount = nextCount;
      this.lastStreamAnswerLen = lastAnswerLen;
      return;
    }
    const appendedEntry = nextCount > this.lastScrollEntryCount;
    const grewAnswer =
      nextCount === this.lastScrollEntryCount &&
      lastAnswerLen > this.lastStreamAnswerLen &&
      !this.userScrolledAway;
    this.lastScrollEntryCount = nextCount;
    this.lastStreamAnswerLen = lastAnswerLen;
    if (appendedEntry) {
      this.userScrolledAway = false;
    }
    if (appendedEntry || grewAnswer) {
      try {
        this.listScroller.scrollEdge(Edge.Bottom);
      } catch (_err) {
        // Ignore if scroller is not yet attached.
      }
    }
  }

  @Computed
  get effectiveScopeKey(): string {
    if (this.scopeKey.trim().length > 0) {
      return this.scopeKey.trim();
    }
    return this.store.sidePanelStore.scopeKeyFor(this.tab.hostId, this.tab.agentId);
  }

  @Computed
  get sideState(): OrbitScopedSideQuestionState {
    const _rev = this.sideQuestionStore.revision;
    if (_rev < 0) {
      // Keep ArkUI V2 reactive dependency on sideQuestionStore.revision
    }
    return this.store.getScopedSideQuestionState(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? ''
    );
  }

  @Computed
  get modelTriggerSnapshot(): SideModelTriggerSnapshot {
    const _hostRev = this.fleetStore.hostDetailRevision;
    const hostId = this.tab.hostId.trim();
    const provider = this.sideState.provider.trim().length > 0
      ? this.sideState.provider.trim()
      : this.store.composerProvider;
    const desiredModel = (this.sideState.model ?? '').trim();
    const desiredEffort = this.sideState.effort.trim();
    if (_hostRev < 0 && hostId.length < 0) {
      return {
        provider: provider,
        modelId: desiredModel,
        modelLabel: formatProviderLabel(provider),
        effortSlug: '',
        effortLabel: '',
        effortShortLabel: '',
        hasEffort: false,
        pillLabel: formatProviderLabel(provider),
        supportsFastMode: false
      };
    }
    const resolved = this.store.resolveModelSelectionFromCore(
      provider,
      desiredModel,
      desiredEffort,
      hostId
    );
    const resolvedModelId: string =
      resolved !== null && resolved.selected_model_id !== null && resolved.selected_model_id.trim().length > 0
        ? resolved.selected_model_id.trim()
        : desiredModel;
    let modelLabel: string = resolved !== null && resolved.selected_model_label.trim().length > 0
      ? resolved.selected_model_label.trim()
      : resolvedModelId;
    if (modelLabel.length === 0) {
      const specs = this.store.modelsForHostProvider(hostId, provider);
      modelLabel = specs.length > 0 ? specs[0].label : formatProviderLabel(provider);
    }
    if (provider === 'claude_code' && modelLabel.startsWith('Claude ')) {
      modelLabel = modelLabel.substring('Claude '.length).trim();
    }
    const effortSlug = resolved !== null ? (resolved.selected_effort ?? '') : desiredEffort;
    const effortLabel = resolved !== null ? (resolved.selected_effort_label ?? '') : '';
    const hasEffort = effortSlug.length > 0 || effortLabel.length > 0;
    const effortShortLabel: ResourceStr = hasEffort
      ? localizedShortEffortResource(
          effortSlug.length > 0 ? effortSlug : effortLabel,
          effortLabel
        )
      : '';
    const pillLabel = effortLabel.length > 0 ? `${modelLabel} ${effortLabel}` : modelLabel;
    const supportsFastMode = this.store.providerModelSupportsFastMode(
      provider,
      resolvedModelId,
      hostId
    );
    return {
      provider: provider,
      modelId: resolvedModelId,
      modelLabel: modelLabel,
      effortSlug: effortSlug,
      effortLabel: effortLabel,
      effortShortLabel: effortShortLabel,
      hasEffort: hasEffort,
      pillLabel: pillLabel,
      supportsFastMode: supportsFastMode
    };
  }

  @Computed
  get canSubmitQuestion(): boolean {
    return (
      this.tab.hostId.trim().length > 0 &&
      (this.sideState.draft.trim().length > 0 || this.sideState.stagedAttachments.length > 0)
    );
  }

  @Computed
  get canPromoteHeaderAction(): boolean {
    return (
      this.sideState.entries.length > 0 &&
      this.store.hostSupportsRichSideSessions(this.tab.hostId)
    );
  }

  @Computed
  get canClearHeaderAction(): boolean {
    return (
      this.sideState.entries.length > 0 ||
      this.sideState.prompt.length > 0 ||
      this.sideState.answer.length > 0 ||
      this.sideState.error.length > 0
    );
  }

  @Computed
  get visibleHeaderActionCount(): number {
    let count: number = 0;
    if (this.canPromoteHeaderAction) {
      count += 1;
    }
    if (this.canClearHeaderAction) {
      count += 1;
    }
    return count;
  }

  @Computed
  get showActionSubHeader(): boolean {
    return !this.compactSheetMode || this.visibleHeaderActionCount > 0;
  }

  @Computed
  get isStopRightAction(): boolean {
    return this.sideState.streaming && !this.canSubmitQuestion;
  }

  private isPickerUserCancellation(err: Object): boolean {
    const raw = err instanceof Error ? err.message : String(err);
    const lower = raw.toLowerCase();
    return lower.includes('cancel') || lower.includes('abort');
  }

  private async pickPhotos(): Promise<void> {
    const scopeKey = this.effectiveScopeKey;
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
    const cwd = this.tab.cwd ?? '';
    try {
      const opts = new photoAccessHelper.PhotoSelectOptions();
      opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opts.maxSelectNumber = 4;
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const result = await photoPicker.select(opts);
      const uris: string[] = result.photoUris;
      for (let i = 0; i < uris.length; i += 1) {
        if (this.effectiveScopeKey !== scopeKey) {
          return;
        }
        await this.store.attachScopedSideQuestionPhotoUri(scopeKey, hostId, agentId, cwd, uris[i]);
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitSideQuestion', 'PhotoViewPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private async launchCamera(): Promise<void> {
    const scopeKey = this.effectiveScopeKey;
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
    const cwd = this.tab.cwd ?? '';
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const profile: cameraPicker.PickerProfile = {
        cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK
      };
      const result = await cameraPicker.pick(hostCtx, [cameraPicker.PickerMediaType.PHOTO], profile);
      if (this.effectiveScopeKey !== scopeKey) {
        return;
      }
      if (result.resultCode === 0 && result.resultUri.length > 0) {
        await this.store.attachScopedSideQuestionPhotoUri(
          scopeKey,
          hostId,
          agentId,
          cwd,
          result.resultUri
        );
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitSideQuestion', 'cameraPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private async pickFiles(): Promise<void> {
    const scopeKey = this.effectiveScopeKey;
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
    const cwd = this.tab.cwd ?? '';
    try {
      const hostCtx = this.getUIContext().getHostContext() as common.Context;
      const docOpts = new picker.DocumentSelectOptions();
      docOpts.maxSelectNumber = 4;
      const docPicker = new picker.DocumentViewPicker(hostCtx);
      const uris: string[] = await docPicker.select(docOpts);
      for (let i = 0; i < uris.length; i += 1) {
        if (this.effectiveScopeKey !== scopeKey) {
          return;
        }
        await this.store.attachScopedSideQuestionDocumentUri(
          scopeKey,
          hostId,
          agentId,
          cwd,
          uris[i]
        );
      }
    } catch (e) {
      const errObj = e as Object;
      orbitLogWarn('OrbitSideQuestion', 'DocumentViewPicker error', errObj);
      if (!this.isPickerUserCancellation(errObj)) {
        this.store.showToastResource($r('app.string.composer_picker_failed_toast'), true);
      }
    }
  }

  private pasteAuthorizedClipboardImage(): void {
    this.showAttachmentPopover = false;
    void this.store.pasteScopedSideQuestionClipboardImage(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? ''
    );
  }

  private submitQuestion(): void {
    if (!this.canSubmitQuestion || this.sideState.isStagingAttachment) {
      return;
    }
    this.showAttachmentPopover = false;
    this.showModelPickerPopup = false;
    this.userScrolledAway = false;
    this.store.triggerHapticPreset('selection');
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.submitScopedSideQuestion(
      this.effectiveScopeKey,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd ?? '',
      this.sideState.draft.trim(),
      'user'
    );
  }

  @Builder
  private buildSideModelPickerSheet() {
    ModelPickerSheet({
      customMode: true,
      customHostId: this.tab.hostId,
      customProvider: this.modelTriggerSnapshot.provider,
      customModel: this.modelTriggerSnapshot.modelId,
      customEffort: this.modelTriggerSnapshot.effortSlug,
      forceShowProviderSwitcher: true,
      onSelectProvider: (provider: string): void => {
        this.store.selectScopedSideQuestionProvider(
          this.effectiveScopeKey,
          this.tab.hostId,
          this.tab.agentId,
          this.tab.cwd ?? '',
          provider
        );
      },
      onSelectModelEffort: (provider: string, model: string, effort: string): void => {
        this.store.selectScopedSideQuestionModelEffort(
          this.effectiveScopeKey,
          this.tab.hostId,
          this.tab.agentId,
          this.tab.cwd ?? '',
          provider,
          model,
          effort
        );
      },
      onSelectEffort: (effort: string): void => {
        this.store.selectScopedSideQuestionEffort(
          this.effectiveScopeKey,
          this.tab.hostId,
          this.tab.agentId,
          this.tab.cwd ?? '',
          effort
        );
      },
      onRequestClose: (): void => {
        this.showModelPickerPopup = false;
      }
    })
  }

  @Builder
  private renderAttachmentPopover() {
    Column({ space: 0 }) {
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.picture'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_photos'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.pickPhotos();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.camera'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_camera'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.launchCamera();
      })

      Button({ type: ButtonType.Normal, stateEffect: true }) {
        OrbitMenuActionRow({
          symbol: $r('sys.symbol.paperclip'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.composer_attach_files'),
          iconSize: OrbitTokens.MENU_SYMBOL_SIZE,
          minRowHeight: OrbitTokens.MENU_ITEM_HEIGHT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
      .padding(0)
      .borderRadius(14)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.showAttachmentPopover = false;
        void this.pickFiles();
      })

      Divider()
        .color(ORBIT_COLOR.hairline)
        .strokeWidth(OrbitTokens.HAIRLINE)
        .margin({
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS,
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD
        })

      PasteButton({
        icon: PasteIconStyle.LINES,
        text: PasteDescription.PASTE,
        buttonType: ButtonType.Normal
      })
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.MENU_ITEM_HEIGHT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .borderRadius(14)
        .align(Alignment.Start)
        .textIconSpace(OrbitTokens.SPACE_MD)
        .fontSize(OrbitTokens.FONT_SUBHEAD)
        .fontWeight(FontWeight.Normal)
        .iconSize(OrbitTokens.MENU_SYMBOL_SIZE)
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .fontColor(ORBIT_COLOR.fgPrimary)
        .iconColor(ORBIT_COLOR.iconPrimary)
        .onClick((_event: ClickEvent, result: PasteButtonOnClickResult): void => {
          if (result === PasteButtonOnClickResult.SUCCESS) {
            this.pasteAuthorizedClipboardImage();
          } else {
            this.showAttachmentPopover = false;
            this.store.showToastResource($r('app.string.composer_paste_failed_toast'), true);
          }
        })
    }
    .width(OrbitTokens.MENU_WIDTH_SIDEBAR)
    .padding(OrbitTokens.MENU_CONTAINER_PADDING)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderAttachmentStrip() {
    if (this.sideState.isStagingAttachment || this.sideState.stagedAttachments.length > 0) {
      Scroll(this.attachmentHScroller) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.sideState.isStagingAttachment) {
            Row() {
              OrbitSpinner({
                spinnerSize: 15,
                tone: 'secondary'
              })
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .justifyContent(FlexAlign.Center)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .accessibilityGroup(true)
            .accessibilityText($r('app.string.common_loading'))
          }

          ForEach(
            this.sideState.stagedAttachments,
            (att: ComposerAttachmentItem): void => {
              if (att.isImage && att.localUri.length > 0) {
                Stack({ alignContent: Alignment.TopEnd }) {
                  Image(att.localUri)
                    .width(52)
                    .height(52)
                    .sourceSize({ width: 104, height: 104 })
                    .objectFit(ImageFit.Cover)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                    .accessibilityText($r('app.string.a11y_preview_item', att.filename))
                    .onClick((): void => {
                      this.store.openImageViewerModal(att.localUri, att.filename);
                    })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(10)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontWeight(FontWeight.Medium)
                      .fontColor([$r('sys.color.font_on_primary')])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .width(22)
                  .height(22)
                  .responseRegion({ x: -2, y: -6, width: 28, height: 30 })
                  .padding(0)
                  .margin(2)
                  .backgroundColor(ORBIT_COLOR.overlayPillBg)
                  .accessibilityText($r('app.string.a11y_remove_item', att.filename))
                  .onClick((): void => {
                    this.store.removeScopedSideQuestionAttachment(this.effectiveScopeKey, att.id);
                  })
                }
                .width(52)
                .height(52)
              } else {
                Row({ space: 4 }) {
                  OrbitIcon({
                    icon: resolveSemanticFileSymbol(att.filename),
                    iconSize: 14,
                    iconColor: ORBIT_COLOR.iconSecondary
                  })
                  Text(att.filename)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .ellipsisMode(EllipsisMode.CENTER)
                    .constraintSize({ maxWidth: 140 })
                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    SymbolGlyph($r('sys.symbol.xmark'))
                      .fontSize(11)
                      .minFontScale(1)
                      .maxFontScale(1)
                      .fontColor([ORBIT_COLOR.iconSecondary])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .width(OrbitTokens.CONTROL_PILL_SM)
                  .height(OrbitTokens.CONTROL_PILL_SM)
                  .responseRegion({ x: -2, y: -6, width: 34, height: OrbitTokens.HIT_COMPACT })
                  .padding(0)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.a11y_remove_item', att.filename))
                  .onClick((): void => {
                    this.store.removeScopedSideQuestionAttachment(this.effectiveScopeKey, att.id);
                  })
                }
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_XS,
                  top: OrbitTokens.SPACE_MICRO,
                  bottom: OrbitTokens.SPACE_MICRO
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .alignItems(VerticalAlign.Center)
              }
            },
            (att: ComposerAttachmentItem): string => att.id
          )
        }
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .onTouch((event: TouchEvent): void => {
        handleOrbitHorizontalScrollTouch(event, this.attachmentHScroller);
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.attachmentHScroller);
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        handleOrbitHorizontalDidScroll(xOffset, scrollState);
      })
      .width('100%')
    }
  }

  @Builder
  private renderHeaderActions(): void {
    Row({ space: OrbitTokens.SPACE_XS }) {
      if (this.canPromoteHeaderAction) {
        Button($r('app.string.sideQuestion_promoteAction'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .onClick((): void => {
            this.store.promoteScopedSideQuestionToSession(this.effectiveScopeKey, false);
            this.store.triggerHapticPreset('selection');
          })
      }

      if (this.canClearHeaderAction) {
        Button($r('app.string.side_question_clear'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .onClick((): void => {
            this.store.clearScopedSideQuestion(this.effectiveScopeKey);
            this.store.triggerHapticPreset('selection');
          })
      }
    }
    .flexShrink(0)
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column({ space: 0 }) {
      if (this.showActionSubHeader) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Column({ space: OrbitTokens.SPACE_MICRO }) {
            if (!this.compactSheetMode) {
              Text($r('app.string.side_question_title'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            }
            Text(
              this.tab.cwd !== null && this.tab.cwd.length > 0
                ? basenameOfPath(this.tab.cwd)
                : this.tab.hostId
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (this.visibleHeaderActionCount > 0) {
            this.renderHeaderActions()
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .alignItems(VerticalAlign.Center)

        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .width('100%')
      }

      // Main-Stage parity conversation stream
      if (this.entryVms.length === 0 && !this.sideState.streaming) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          SymbolGlyph($r('sys.symbol.questionmark_circle'))
            .fontSize(28)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.fgMuted])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
          Text($r('app.string.side_question_empty_hint'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .textAlign(TextAlign.Center)
            .lineHeight(OrbitTokens.LINE_HEIGHT_META)
            .constraintSize({ maxWidth: 280 })
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_XL, right: OrbitTokens.SPACE_XL })
        .alignItems(HorizontalAlign.Center)
      } else {
        Scroll(this.listScroller) {
          Column({ space: OrbitTokens.SPACE_LG }) {
            if (this.entryVms.length === 0 && this.sideState.streaming) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                OrbitSpinner({ spinnerSize: 13, tone: 'muted' })
                Text($r('app.string.sideQuestion_thinkingLabel'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            } else {
              Repeat<OrbitSideQuestionEntryVm>(this.entryVms)
                .each((ri: RepeatItem<OrbitSideQuestionEntryVm>): void => {
                  SideQuestionEntryRow({
                    entry: ri.item,
                    hostId: this.tab.hostId,
                    agentId: this.tab.agentId ?? '',
                    cwd: this.tab.cwd ?? '',
                    inSheet: this.compactSheetMode,
                    onPromoteToEdit: (): void => {
                      this.store.promoteScopedSideQuestionToSession(this.effectiveScopeKey, false);
                      this.store.triggerHapticPreset('selection');
                    }
                  })
                })
                .key((entry: OrbitSideQuestionEntryVm, index: number): string =>
                  entry.id.length > 0 ? entry.id : `entry_${index}`
                )
            }
          }
          .width('100%')
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG,
            top: OrbitTokens.SPACE_LG,
            bottom: OrbitTokens.SPACE_MD
          })
          .alignItems(HorizontalAlign.Start)
        }
        .align(Alignment.Top)
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
        .onWillScroll(
          (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource)) {
              if (yOffset < -2) {
                this.userScrolledAway = true;
              }
              if (Math.abs(yOffset) > 1 && this.store.keyboardHeightVp > 0) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            }
          }
        )
        .onScrollEdge((side: Edge): void => {
          if (side === Edge.Bottom) {
            this.userScrolledAway = false;
          }
        })
      }

      // Exact Main-Stage Orbital Quiet Precision Docked Composer Card
      Column() {
        Column() {
          this.renderAttachmentStrip()

          TextArea({
            placeholder: $r('app.string.side_question_input_placeholder'),
            text: this.sideState.draft
          })
            .attributeModifier(
              orbitComposerArea(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted)
            )
            .width('100%')
            .constraintSize({ minHeight: 34, maxHeight: 132 })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_SM,
              bottom: OrbitTokens.SPACE_XS
            })
            .enableKeyboardOnFocus(false)
            .enterKeyType(this.store.enterToSend ? EnterKeyType.Send : EnterKeyType.NEW_LINE)
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((val: string): void => {
              this.store.setScopedSideQuestionDraft(
                this.effectiveScopeKey,
                this.tab.hostId,
                this.tab.agentId,
                this.tab.cwd ?? '',
                val
              );
            })
            .onSubmit((enterKey: EnterKeyType): void => {
              if (!shouldSubmitOnComposerEnterKey(enterKey)) {
                return;
              }
              this.submitQuestion();
            })

          // Bottom Control Bar (32vp visual controls on exact 40vp pitch matching Main Stage OmniComposer)
          Row({ space: OrbitTokens.SPACE_SM }) {
            // Bottom-left `+` Attachment Button + Native Popover (Photos, Camera, Files, PasteButton)
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.plus'))
                .fontSize(16)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([
                  this.tab.hostId.trim().length > 0
                    ? ORBIT_COLOR.iconSecondary
                    : ORBIT_COLOR.fgMuted
                ])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
            .padding(0)
            .backgroundColor(Color.Transparent)
            .hoverEffect(HoverEffect.Highlight)
            .accessibilityText($r('app.string.a11y_attach_media_files'))
            .bindPopup(this.showAttachmentPopover, {
              builder: this.renderAttachmentPopover(),
              placement: Placement.TopLeft,
              enableArrow: false,
              targetSpace: OrbitTokens.SPACE_SM,
              radius: OrbitTokens.HEADER_MENU_RADIUS,
              shadow: ShadowStyle.OUTER_DEFAULT_MD,
              backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
              mask: true,
              autoCancel: true,
              focusable: true,
              onStateChange: (ev): void => {
                if (!ev.isVisible) {
                  this.showAttachmentPopover = false;
                }
              }
            })
            .onClick((): void => {
              if (this.tab.hostId.trim().length === 0) {
                this.store.showToastResource($r('app.string.composer_select_host_toast'), false);
                return;
              }
              this.store.triggerHapticPreset('selection');
              if (this.showModelPickerPopup) {
                this.showModelPickerPopup = false;
              }
              if (this.showAttachmentPopover) {
                this.clearDeferredPopupTimer();
                this.showAttachmentPopover = false;
                return;
              }
              this.runAfterKeyboardDismiss((): void => {
                this.showAttachmentPopover = true;
              });
            })

            // Interactive Provider + Model + Thinking Effort Picker Trigger (exact OmniComposer parity)
            Stack({ alignContent: Alignment.Start }) {
              Row()
                .width(124)
                .constraintSize({ maxWidth: '100%' })
                .height(OrbitTokens.HIT_COMPACT)
                .hitTestBehavior(HitTestMode.None)
                .bindPopup(this.showModelPickerPopup, {
                  builder: this.buildSideModelPickerSheet(),
                  placement: Placement.Top,
                  enableArrow: false,
                  targetSpace: OrbitTokens.SPACE_SM,
                  radius: OrbitTokens.HEADER_MENU_RADIUS,
                  shadow: ShadowStyle.OUTER_DEFAULT_MD,
                  backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
                  mask: true,
                  autoCancel: true,
                  focusable: true,
                  onStateChange: (event): void => {
                    if (!event.isVisible) {
                      this.showModelPickerPopup = false;
                    }
                  }
                })

              Button({ type: ButtonType.Normal, stateEffect: true }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  OrbitProviderBrandIcon({ provider: this.modelTriggerSnapshot.provider, iconSize: 14 })
                  Text(this.modelTriggerSnapshot.modelLabel)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .flexShrink(1)
                  if (this.modelTriggerSnapshot.hasEffort) {
                    Text(this.modelTriggerSnapshot.effortShortLabel)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ minWidth: 22 })
                      .flexShrink(2)
                  }
                  SymbolGlyph($r('sys.symbol.chevron_down'))
                    .fontSize(11)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.fgMuted])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .flexShrink(0)
                }
                .constraintSize({ maxWidth: '100%' })
                .justifyContent(FlexAlign.Start)
                .alignItems(VerticalAlign.Center)
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
              .padding({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_SM,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
              .hoverEffect(HoverEffect.Highlight)
              .accessibilityText(
                $r('app.string.a11y_model_selector', this.modelTriggerSnapshot.pillLabel)
              )
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                if (this.showAttachmentPopover) {
                  this.showAttachmentPopover = false;
                }
                if (this.showModelPickerPopup) {
                  this.clearDeferredPopupTimer();
                  this.showModelPickerPopup = false;
                  return;
                }
                this.runAfterKeyboardDismiss((): void => {
                  this.showModelPickerPopup = true;
                  const hostId = this.tab.hostId.trim();
                  if (
                    hostId.length > 0 &&
                    this.store.modelsForHostProvider(hostId, this.modelTriggerSnapshot.provider).length === 0
                  ) {
                    if (hostId === this.store.selectedHostId.trim()) {
                      this.store.refreshModelsAndQuotas(false);
                    } else {
                      this.store.refreshModelsForHostSilent(hostId, false);
                    }
                  }
                });
              })
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .layoutWeight(1)
            .clip(true)

            // Fast Mode Toggle Button (shown when model supports fast mode or fast mode is active)
            if (this.modelTriggerSnapshot.supportsFastMode || this.sideState.fastMode) {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                SymbolGlyph(
                  this.sideState.fastMode
                    ? $r('sys.symbol.bolt_fill')
                    : $r('sys.symbol.bolt')
                )
                  .fontSize(15)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([
                    this.sideState.fastMode
                      ? ORBIT_COLOR.accentPrimary
                      : ORBIT_COLOR.iconSecondary
                  ])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(OrbitTokens.CONTROL_PILL_MD)
              .height(OrbitTokens.CONTROL_PILL_MD)
              .responseRegion({ x: -4, y: -4, width: OrbitTokens.HIT_COMPACT, height: OrbitTokens.HIT_COMPACT })
              .padding(0)
              .backgroundColor(
                this.sideState.fastMode
                  ? ORBIT_COLOR.accentPrimarySoft
                  : Color.Transparent
              )
              .hoverEffect(HoverEffect.Highlight)
              .accessibilitySelected(this.sideState.fastMode)
              .accessibilityText(
                this.sideState.fastMode
                  ? $r('app.string.a11y_fast_mode_on')
                  : $r('app.string.a11y_fast_mode_off')
              )
              .onClick((): void => {
                this.store.toggleScopedSideQuestionFastMode(
                  this.effectiveScopeKey,
                  this.tab.hostId,
                  this.tab.agentId,
                  this.tab.cwd ?? ''
                );
              })
            }

            // Right Action Button: Staging Spinner / Stop ■ / Send ↑
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              if (this.canSubmitQuestion && this.sideState.isStagingAttachment) {
                OrbitSpinner({
                  spinnerSize: 13,
                  tone: 'onAccent'
                })
              } else {
                SymbolGlyph(
                  this.isStopRightAction
                    ? $r('sys.symbol.square_fill')
                    : $r('sys.symbol.arrow_up')
                )
                  .fontSize(this.isStopRightAction ? 11 : 15)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontWeight(FontWeight.Medium)
                  .fontColor([
                    this.isStopRightAction
                      ? ORBIT_COLOR.statusDanger
                      : (this.canSubmitQuestion ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgMuted)
                  ])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
            }
            .width(OrbitTokens.CONTROL_PILL_MD)
            .height(OrbitTokens.CONTROL_PILL_MD)
            .responseRegion({ x: -4, y: -8, width: 42, height: OrbitTokens.HIT_MIN })
            .padding(0)
            .enabled(
              this.isStopRightAction ||
                (this.canSubmitQuestion && !this.sideState.isStagingAttachment)
            )
            .backgroundColor(
              this.isStopRightAction
                ? ORBIT_COLOR.subtleSurface
                : (this.canSubmitQuestion ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.subtleSurface)
            )
            .opacity(
              this.sideState.isStagingAttachment && this.canSubmitQuestion
                ? 0.62
                : (this.isStopRightAction || this.canSubmitQuestion ? 1 : 0.6)
            )
            .hoverEffect(HoverEffect.Highlight)
            .accessibilityText(
              this.isStopRightAction
                ? $r('app.string.action_stop')
                : $r('app.string.action_send')
            )
            .onClick((): void => {
              if (this.isStopRightAction) {
                this.store.cancelScopedSideQuestion(this.effectiveScopeKey);
                this.store.triggerHapticPreset('selection');
              } else {
                this.submitQuestion();
              }
            })
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: 0,
            bottom: OrbitTokens.SPACE_XS
          })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .padding({ top: OrbitTokens.SPACE_XS })
        .borderRadius(OrbitTokens.RADIUS_XL)
        .attributeModifier(OrbitTheme.dockedCard(this.store.palette))
        .onTouch((_ev: TouchEvent): void => {})
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .backgroundColor(Color.Transparent)
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: resolveComposerOuterBottomPaddingVp(this.store.keyboardHeightVp, this.store.safeBottomVp)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
