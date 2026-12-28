import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { UIContext, UIUtils } from '@kit.ArkUI';
import {
  StepDisplayMode,
  TurnFoldHintDto,
  WorkSummaryClauseDto,
  resolveScopedCwd,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import { resolveEffectiveOrbitLanguage } from '../../model/OrbitDeviceBridge';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';
import { RichMarkdownView } from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import {
  STEP_GROUP_AUTO_COLLAPSE_DELAY_MS,
  StepFoldSliceResult,
  countTrailingUnrecoveredFailures,
  formatElapsedDurationSec,
  isThoughtOnlyStepGroup,
  resolveStepFoldSlice,
  resolveStepGroupEffectiveExpanded
} from './StageFoldLogic';
import { StageThinkingRow } from './StageThinkingRow';
import {
  STAGE_ALERT_ICON_SPEC,
  StageToolRow,
  StageToolStepGlyph,
  TRACE_CHILD_ROW_MIN_HEIGHT_VP,
  TRACE_HEADER_ROW_MIN_HEIGHT_VP,
  TRACE_ICON_SLOT_VP,
  ToolStepIconSpec,
  resolveToolStepIconSpec
} from './StageToolRow';

const STEP_FAILURE_SUFFIX_REGEX: RegExp = /\s+with\s+(\d+)\s+failures?$/i;
const STEP_SHIMMER_DURATION_MS: number = 1800;

export const STEP_ROW_PRESS_BG_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  Color.Transparent,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const NOOP_HIDE_EARLIER: () => void = (): void => {};

class StageStepHeaderRowModifier implements AttributeModifier<CommonAttribute> {
  private readonly label: ResourceStr;
  private readonly failureCount: number;

  constructor(label: ResourceStr, failureCount: number) {
    this.label = label;
    this.failureCount = failureCount;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(Color.Transparent);
    const text: ResourceStr = this.label;
    if (typeof text === 'string') {
      instance.accessibilityText(text);
    } else {
      instance.accessibilityText(text);
    }
    if (this.failureCount > 0) {
      instance.accessibilityDescription($r('app.string.stage_failed_count_suffix', this.failureCount));
    } else {
      instance.accessibilityDescription('');
    }
  }

  applyPressedAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(ORBIT_COLOR.headerBtnPressed);
  }
}

// Matches sibling `orbitTextMeta` chrome font scaling (1.45x) on live elapsed timers.
const STEP_LIVE_ELAPSED_MONO_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

function applyStepSyncSafely(mutate: () => void): void {
  try {
    UIUtils.applySync(mutate);
  } catch (_err) {
    mutate();
  }
}

/**
 * Desktop-parity unified step disclosure (`TurnWorkedDisclosure` + `TurnActivityDisclosure`
 * from `apps/desktop/src/components/stage/stage-step-group.tsx`).
 *
 * - Flat borderless Trace header directly on `--bg-canvas` (zero outer card/border).
 * - Defaults to collapsed (both live and settled) unless `autoOpenForError` triggers
 *   for a trailing unrecovered failure; explicit user toggles always take precedence.
 * - Completed tool groups render iconless (showing `AlertTriangle` only on unrecovered
 *   failure); thought-only disclosures show static thinking icon; active groups show the
 *   running tool/thinking icon + smooth shimmer + live elapsed timer.
 */
function localizeWorkSummaryClauseStructured(
  clause: WorkSummaryClauseDto,
  lang: string
): string {
  const target = clause.target !== undefined && clause.target !== null ? clause.target.trim() : '';
  const isZh = lang === 'zh_CN';
  const isJa = lang === 'ja_JP';
  if (isZh) {
    const failed = clause.failed === true;
    let base = '';
    switch (clause.kind) {
      case 'edited_files':
        base = target.length > 0 ? `编辑了 ${target}` : '编辑了文件';
        break;
      case 'created_files':
        base = target.length > 0 ? `创建了 ${target}` : '创建了文件';
        break;
      case 'read_files':
        base = target.length > 0 ? `读取了 ${target}` : '读取了文件';
        break;
      case 'searched_files':
        base = '搜索了代码';
        break;
      case 'looked_for_files':
        base = '查找了文件';
        break;
      case 'searched_web':
        if (failed) {
          return '搜索网页失败';
        }
        base = '搜索了网页';
        break;
      case 'ran_commands':
        if (failed) {
          return '命令执行失败';
        }
        base = '执行了命令';
        break;
      case 'ran_agents':
        base = '运行了子代理';
        break;
      case 'used_integration':
        base = target.length > 0 ? `调用了 ${target} 集成` : '调用了集成';
        break;
      case 'used_tools':
        base = target.length > 0 ? `调用了 ${target}` : '调用了工具';
        break;
      case 'updated_plan':
        if (failed) {
          return '更新计划失败';
        }
        base = '更新了计划';
        break;
      case 'thought':
        base = target.length > 0 ? `思考了 ${target}` : '进行了思考';
        break;
      case 'asked_question':
        base = '提出了问题';
        break;
      case 'checked_permissions':
        base = '检查了权限';
        break;
      case 'notes':
        base = `${Math.max(1, clause.count)} 条说明`;
        break;
      case 'declined':
        return '已拒绝';
      case 'completed_steps':
        base = '已完成步骤';
        break;
      default:
        return '';
    }
    return failed ? `${base}（失败）` : base;
  }
  if (isJa) {
    const failed = clause.failed === true;
    let base = '';
    switch (clause.kind) {
      case 'edited_files':
        base = target.length > 0 ? `${target} を編集` : 'ファイルを編集';
        break;
      case 'created_files':
        base = target.length > 0 ? `${target} を作成` : 'ファイルを作成';
        break;
      case 'read_files':
        base = target.length > 0 ? `${target} を読み取り` : 'ファイルを読み取り';
        break;
      case 'searched_files':
        base = 'コードを検索';
        break;
      case 'looked_for_files':
        base = 'ファイルを検索';
        break;
      case 'searched_web':
        if (failed) {
          return 'Web検索に失敗';
        }
        base = 'Webを検索';
        break;
      case 'ran_commands':
        if (failed) {
          return 'コマンド失敗';
        }
        base = 'コマンドを実行';
        break;
      case 'ran_agents':
        base = 'サブエージェントを実行';
        break;
      case 'used_integration':
        base = target.length > 0 ? `${target} 連携を使用` : '連携を使用';
        break;
      case 'used_tools':
        base = target.length > 0 ? `${target} を使用` : 'ツールを使用';
        break;
      case 'updated_plan':
        if (failed) {
          return 'プラン更新に失敗';
        }
        base = 'プランを更新';
        break;
      case 'thought':
        base = target.length > 0 ? `${target} 思考` : '思考';
        break;
      case 'asked_question':
        base = '質問しました';
        break;
      case 'checked_permissions':
        base = '権限を確認';
        break;
      case 'notes':
        base = `${Math.max(1, clause.count)} 件のメモ`;
        break;
      case 'declined':
        return '拒否されました';
      case 'completed_steps':
        base = 'ステップ完了';
        break;
      default:
        return '';
    }
    return failed ? `${base}（失敗）` : base;
  }
  return '';
}

/**
 * Localizes settled step-group summaries using Rust-projected structured `WorkSummaryClauseDto[]`
 * when available (eliminating brittle English-sentence regex parsing for zh-CN / ja-JP), with a
 * clean fallback to `localizeWorkSummaryLabel` for live streaming strings or legacy caches.
 */
export function localizeWorkSummary(
  clauses: WorkSummaryClauseDto[] | undefined | null,
  raw: string,
  appLanguage: string,
  includesFailure: boolean = false
): string {
  const lang = resolveEffectiveOrbitLanguage(appLanguage);
  if ((lang === 'zh_CN' || lang === 'ja_JP') && clauses !== undefined && clauses !== null && clauses.length > 0) {
    const rendered: string[] = [];
    let clauseIndicatesFailure = false;
    for (let i = 0; i < clauses.length; i++) {
      const c = clauses[i];
      if (c.failed === true || c.kind === 'declined') {
        clauseIndicatesFailure = true;
      }
      const part = localizeWorkSummaryClauseStructured(c, lang);
      if (part.length > 0) {
        rendered.push(part);
      }
    }
    if (rendered.length > 0) {
      const sep = '、';
      const clean = raw.trim();
      const failMatch = clean.match(STEP_FAILURE_SUFFIX_REGEX);
      let failureSuffix = '';
      if (failMatch !== null) {
        failureSuffix = lang === 'zh_CN' ? `（${failMatch[1]} 项失败）` : `（${failMatch[1]} 件失敗）`;
      } else if (includesFailure && !clauseIndicatesFailure) {
        failureSuffix = lang === 'zh_CN' ? '（失败）' : '（失敗）';
      }
      return `${rendered.join(sep)}${failureSuffix}`;
    }
  }
  return localizeWorkSummaryLabel(raw, appLanguage);
}

function localizeWorkSummaryClauseZh(clause: string): string {
  const c = clause.trim();
  const lower = c.toLowerCase();
  if (lower === 'edited files' || lower === 'edited a file') {
    return '编辑了文件';
  }
  if (lower === 'read files' || lower === 'read a file') {
    return '读取了文件';
  }
  if (lower === 'ran commands' || lower === 'ran a command') {
    return '执行了命令';
  }
  if (lower === 'ran agents' || lower === 'ran an agent' || lower === 'ran subagents' || lower === 'ran a subagent') {
    return '运行了子代理';
  }
  if (lower === 'searched code' || lower === 'searched files') {
    return '搜索了代码';
  }
  if (lower === 'searched web' || lower === 'searched the web') {
    return '搜索了网页';
  }
  if (lower === 'fetched web' || lower === 'fetched a web page' || lower === 'fetched web pages') {
    return '抓取了网页';
  }
  if (lower === 'used tools' || lower === 'used a tool') {
    return '调用了工具';
  }
  if (lower === 'updated plan' || lower === 'updated the plan') {
    return '更新了计划';
  }
  if (lower === 'editing files' || lower === 'editing a file') {
    return '正在编辑文件';
  }
  if (lower === 'reading files' || lower === 'reading a file') {
    return '正在读取文件';
  }
  if (lower === 'running commands' || lower === 'running a command') {
    return '正在执行命令';
  }
  if (lower === 'running agents' || lower === 'running an agent') {
    return '正在运行子代理';
  }
  if (lower === 'searching code' || lower === 'searching files') {
    return '正在搜索代码';
  }
  if (lower === 'searching web' || lower === 'searching the web') {
    return '正在搜索网页';
  }
  if (lower === 'using tools' || lower === 'using a tool') {
    return '正在调用工具';
  }
  if (lower.startsWith('used ') && lower.endsWith(' integration')) {
    const name = c.slice(5, c.length - ' integration'.length).trim();
    return `调用了 ${name} 集成`;
  }
  if (lower.startsWith('using ') && lower.endsWith(' integration')) {
    const name = c.slice(6, c.length - ' integration'.length).trim();
    return `正在调用 ${name} 集成`;
  }
  return c;
}

export function localizeWorkSummaryLabel(raw: string, appLanguage: string): string {
  const clean = raw.trim();
  if (clean.length === 0) {
    return '';
  }
  if (resolveEffectiveOrbitLanguage(appLanguage) !== 'zh_CN') {
    return clean;
  }
  let body = clean;
  let failureSuffix = '';
  const failMatch = body.match(STEP_FAILURE_SUFFIX_REGEX);
  if (failMatch !== null && failMatch.index !== undefined) {
    body = body.slice(0, failMatch.index).trim();
    failureSuffix = `（${failMatch[1]} 项失败）`;
  }
  const parts = body.split(',').map((seg: string): string => localizeWorkSummaryClauseZh(seg));
  return `${parts.join('、')}${failureSuffix}`;
}

@ComponentV2
export struct StageStepGroup {
  @Param items: OrbitTimelineItemModel[] = [];
  @Param foldHint: TurnFoldHintDto | null = null;
  @Param earlierStepsRevealed: boolean = false;
  @Param groupKey: string = '';
  @Param disclosureMode: string = 'activity'; // 'worked' | 'activity'
  @Param stepDisplayMode: StepDisplayMode = 'expand_active';
  @Param userExpandState: number = 0; // 0 = auto, 1 = user expanded, -1 = user collapsed
  @Param autoOpenForError: boolean = false;
  @Param showSummaryHeader: boolean = true;
  @Param isActive: boolean = false;
  @Param isTrailingLatest: boolean = false;
  @Param workSummaryLabel: string = '';
  @Param workSummaryClauses: WorkSummaryClauseDto[] = [];
  @Param workSummaryLiveLabel: string = '';
  @Param workSummaryIncludesFailure: boolean = false;
  @Param unrecoveredFailureCount: number = 0;
  @Param workDurationMs: number = 0;
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;
  @Param turnIndex: number = 0;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';
  @Param onToggleStepsExpanded: (nextExpanded: boolean) => void = (_next: boolean) => {};
  @Param onRevealEarlier: () => void = () => {};
  @Param onHideEarlier: () => void = NOOP_HIDE_EARLIER;

  @Local private shimmerOpacity: number = 1.0;
  @Local private holdingAutoCollapse: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private isHeaderAttached: boolean = false;
  private isAlive: boolean = false;
  private shimmerRunning: boolean = false;
  private reuseShimmerTimerId: number = -1;
  private autoCollapseTimerId: number = -1;
  private lastAutoExpandGroupKey: string = '';
  private lastAutoExpandMode: StepDisplayMode = 'expand_active';
  private lastAutoExpandCandidate: boolean = false;

  private clearReuseShimmerTimer(): void {
    if (this.reuseShimmerTimerId !== -1) {
      clearTimeout(this.reuseShimmerTimerId);
      this.reuseShimmerTimerId = -1;
    }
  }

  private clearAutoCollapseTimer(clearHold: boolean = true): void {
    if (this.autoCollapseTimerId !== -1) {
      clearTimeout(this.autoCollapseTimerId);
      this.autoCollapseTimerId = -1;
    }
    if (clearHold && this.holdingAutoCollapse) {
      this.holdingAutoCollapse = false;
    }
  }

  private computeAutoExpandCandidate(): boolean {
    return (
      this.stepDisplayMode === 'expand_active' &&
      this.disclosureMode !== 'worked' &&
      this.isActive &&
      this.isTrailingLatest &&
      this.items.length > 0
    );
  }

  private resetAutoCollapseTracking(): void {
    this.clearAutoCollapseTimer(true);
    this.lastAutoExpandGroupKey = this.groupKey;
    this.lastAutoExpandMode = this.stepDisplayMode;
    this.lastAutoExpandCandidate = this.computeAutoExpandCandidate();
  }

  aboutToAppear(): void {
    this.isAlive = true;
    this.resetAutoCollapseTracking();
  }

  aboutToReuse(): void {
    this.isAlive = true;
    this.resetAutoCollapseTracking();
    this.clearReuseShimmerTimer();
    this.isHeaderAttached = this.showSummaryHeader && this.items.length > 0;
    if (!this.isHeaderAttached || !this.isActive || this.shellStore.reducedMotion) {
      this.stopShimmerAnimation(false);
      return;
    }
    // Defer starting implicit animation out of `@ReusableV2` Measure/Layout reuse pass to avoid
    // re-entrant `PipelineContext::FlushUITasks()` on active rows.
    this.reuseShimmerTimerId = setTimeout((): void => {
      this.reuseShimmerTimerId = -1;
      if (this.isHeaderAttached) {
        this.syncShimmerAnimation();
      }
    }, 0);
  }

  aboutToRecycle(): void {
    this.isAlive = false;
    this.clearAutoCollapseTimer(true);
    this.clearReuseShimmerTimer();
    this.isHeaderAttached = false;
    this.stopShimmerAnimation(false);
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.clearAutoCollapseTimer(true);
    this.clearReuseShimmerTimer();
    this.isHeaderAttached = false;
    this.stopShimmerAnimation(false);
  }

  @Monitor('groupKey', 'stepDisplayMode', 'disclosureMode', 'isActive', 'isTrailingLatest', 'userExpandState', 'autoOpenForError')
  onAutoCollapseInputsChanged(_mon: IMonitor): void {
    const nextCandidate = this.computeAutoExpandCandidate();
    const sameGroup = this.lastAutoExpandGroupKey === this.groupKey;
    const stayedExpandActive =
      this.lastAutoExpandMode === 'expand_active' && this.stepDisplayMode === 'expand_active';
    const shouldEnterCooldown =
      sameGroup &&
      stayedExpandActive &&
      this.lastAutoExpandCandidate &&
      !nextCandidate &&
      this.userExpandState === 0 &&
      !this.autoOpenForError;

    this.lastAutoExpandGroupKey = this.groupKey;
    this.lastAutoExpandMode = this.stepDisplayMode;
    this.lastAutoExpandCandidate = nextCandidate;

    if (shouldEnterCooldown) {
      this.clearAutoCollapseTimer(false);
      this.holdingAutoCollapse = true;
      const expectedKey = this.groupKey;
      this.autoCollapseTimerId = setTimeout((): void => {
        this.autoCollapseTimerId = -1;
        if (!this.isAlive || this.groupKey !== expectedKey) {
          return;
        }
        this.holdingAutoCollapse = false;
      }, STEP_GROUP_AUTO_COLLAPSE_DELAY_MS);
    } else if (
      !sameGroup ||
      !stayedExpandActive ||
      nextCandidate ||
      this.userExpandState !== 0 ||
      this.autoOpenForError
    ) {
      this.clearAutoCollapseTimer(true);
    }
  }

  @Monitor('isActive', 'shellStore.reducedMotion', 'store.isAppInBackground')
  onShimmerInputChanged(_mon: IMonitor): void {
    this.syncShimmerAnimation();
  }

  private stopShimmerAnimation(allowFlush: boolean = true): void {
    const wasActive = this.shimmerRunning || this.shimmerOpacity !== 1.0;
    this.shimmerRunning = false;
    if (!wasActive) {
      return;
    }
    if (!allowFlush) {
      // Never call `flushUIUpdates()` / `animateTo()` during teardown (`~CustomNodeBase` / recycle),
      // as re-entrant `PipelineContext::FlushUITasks()` triggers `__cxa_pure_virtual` SIGABRT.
      this.shimmerOpacity = 1.0;
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyStepSyncSafely((): void => {
          this.shimmerOpacity = 1.0;
        });
      });
    } catch (_err) {
      this.shimmerOpacity = 1.0;
    }
  }

  private syncShimmerAnimation(): void {
    const shouldShimmer: boolean =
      this.isHeaderAttached &&
      this.isActive &&
      !this.shellStore.reducedMotion &&
      !this.store.isAppInBackground;
    if (!shouldShimmer) {
      if (this.shimmerRunning || this.shimmerOpacity !== 1.0) {
        this.stopShimmerAnimation();
      }
      return;
    }
    if (this.shimmerRunning) {
      return;
    }
    const durationMs: number = OrbitTheme.resolveDuration(
      STEP_SHIMMER_DURATION_MS,
      this.shellStore.reducedMotion
    );
    if (durationMs <= 0) {
      this.stopShimmerAnimation();
      return;
    }
    this.shimmerRunning = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        applyStepSyncSafely((): void => {
          this.shimmerOpacity = 0.96;
        });
      });
      uiCtx.animateTo(
        {
          duration: durationMs,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate,
          expectedFrameRateRange: { expected: 30, min: 15, max: 60 }
        },
        (): void => {
          applyStepSyncSafely((): void => {
            this.shimmerOpacity = 0.48;
          });
        }
      );
    } catch (_err) {
      this.shimmerRunning = false;
      this.shimmerOpacity = 1.0;
    }
  }

  @Computed
  get foldSlice(): StepFoldSliceResult {
    return resolveStepFoldSlice(this.items, this.foldHint, this.earlierStepsRevealed);
  }

  @Computed
  get effectiveExpanded(): boolean {
    if (!this.showSummaryHeader) {
      return true;
    }
    const candidate =
      this.stepDisplayMode === 'expand_active' &&
      this.disclosureMode !== 'worked' &&
      this.isActive &&
      this.isTrailingLatest &&
      this.items.length > 0;
    return resolveStepGroupEffectiveExpanded(
      this.userExpandState,
      this.autoOpenForError,
      this.stepDisplayMode,
      candidate,
      this.holdingAutoCollapse
    );
  }

  @Computed
  get isThoughtOnly(): boolean {
    return this.disclosureMode !== 'worked' && isThoughtOnlyStepGroup(this.items);
  }

  /**
   * When a thought-only group contains a single thinking block with no hidden earlier steps,
   * render its body directly under this header instead of nesting a second identical
   * collapsible `StageThinkingRow` header (`思考了 7s >` inside `思考了 7s v`).
   */
  @Computed
  get singleInlineThoughtText(): string {
    if (
      !this.showSummaryHeader ||
      !this.isThoughtOnly ||
      this.foldSlice.hiddenCount > 0 ||
      this.visibleItems.length !== 1
    ) {
      return '';
    }
    return this.visibleItems[0].rawText.trim();
  }

  @Computed
  get isSingleThoughtGroup(): boolean {
    return (
      this.showSummaryHeader &&
      this.isThoughtOnly &&
      this.foldSlice.hiddenCount === 0 &&
      this.visibleItems.length === 1
    );
  }

  @Computed
  get canExpandHeader(): boolean {
    if (this.isSingleThoughtGroup) {
      return this.singleInlineThoughtText.length > 0;
    }
    return true;
  }

  @Computed
  get effectiveUnrecoveredCount(): number {
    if (this.unrecoveredFailureCount > 0) {
      return this.unrecoveredFailureCount;
    }
    return countTrailingUnrecoveredFailures(this.items);
  }

  @Computed
  get hasUnrecoveredFailure(): boolean {
    return (
      !this.isActive &&
      (this.effectiveUnrecoveredCount > 0 ||
        this.workSummaryIncludesFailure ||
        this.foldSlice.trailingFailureStart !== null)
    );
  }

  @Computed
  get activeLiveToolItem(): OrbitTimelineItemModel | null {
    if (!this.isActive || this.items.length === 0) {
      return null;
    }
    for (let i = this.items.length - 1; i >= 0; i--) {
      const it = this.items[i];
      if (
        it.itemType === 'tool_call' &&
        (it.status === 'running' || (it.stepDescriptor !== null && it.stepDescriptor.is_running))
      ) {
        return it;
      }
    }
    const last = this.items[this.items.length - 1];
    if (last.itemType === 'tool_call') {
      return last;
    }
    return null;
  }

  @Computed
  get activeLiveToolIconSpec(): ToolStepIconSpec {
    const liveTool: OrbitTimelineItemModel | null = this.activeLiveToolItem;
    if (liveTool === null) {
      return resolveToolStepIconSpec(null, '');
    }
    return resolveToolStepIconSpec(liveTool.stepDescriptor, liveTool.title);
  }

  @Computed
  get liveElapsedLabel(): string {
    if (!this.isActive) {
      return '';
    }
    const liveTool = this.activeLiveToolItem;
    const startMs =
      liveTool !== null && liveTool.startedAtMs > 0
        ? liveTool.startedAtMs
        : this.startedAtMs;
    if (startMs <= 0) {
      return '';
    }
    const elapsedSec = Math.max(0, this.store.liveClockSec - Math.floor(startMs / 1000));
    return elapsedSec >= 1 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Computed
  get activeHeaderTitle(): ResourceStr {
    const liveTool = this.activeLiveToolItem;
    if (this.workSummaryLiveLabel.trim().length > 0) {
      return localizeWorkSummaryLabel(this.workSummaryLiveLabel, this.store.appLanguage);
    }
    if (liveTool !== null && liveTool.stepDescriptor !== null) {
      const desc = liveTool.stepDescriptor;
      const effCwd = resolveScopedCwd(this.hostId, this.cwd, this.store.selectedHostId, this.store.activeCwd);
      const target = desc.target.length > 0
        ? stripWorkspacePrefix(desc.target, effCwd)
        : '';
      return target.length > 0 ? `${desc.verb} ${target}` : desc.verb;
    }
    if (this.items.length > 0 && this.items[this.items.length - 1].itemType === 'assistant_thinking') {
      return $r('app.string.stage_thinking_active');
    }
    return $r('app.string.stage_working');
  }

  @Computed
  get settledHeaderTitle(): ResourceStr {
    if (this.disclosureMode === 'worked') {
      if (this.workDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.workDurationMs / 1000));
        return $r('app.string.stage_worked_for', dur);
      }
      if (this.workSummaryLabel.trim().length > 0 || this.workSummaryClauses.length > 0) {
        return localizeWorkSummary(
          this.workSummaryClauses,
          this.workSummaryLabel,
          this.store.appLanguage,
          this.workSummaryIncludesFailure
        );
      }
      return $r('app.string.stage_worked');
    }
    if (this.isThoughtOnly) {
      if (this.thoughtDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.thoughtDurationMs / 1000));
        return $r('app.string.stage_thought_for', dur);
      }
      return this.items.length > 1
        ? $r('app.string.stage_thought_process')
        : $r('app.string.stage_thought_about_it');
    }
    if (this.workSummaryLabel.trim().length > 0 || this.workSummaryClauses.length > 0) {
      return localizeWorkSummary(
        this.workSummaryClauses,
        this.workSummaryLabel,
        this.store.appLanguage,
        this.workSummaryIncludesFailure
      );
    }
    return $r('app.string.stage_worked');
  }

  @Computed
  get showFailureSuffix(): boolean {
    return (
      !this.isActive &&
      this.effectiveUnrecoveredCount > 0 &&
      (this.disclosureMode === 'worked' || !this.workSummaryIncludesFailure)
    );
  }

  @Computed
  get visibleItems(): OrbitTimelineItemModel[] {
    const startIdx = this.foldSlice.startIndex;
    if (startIdx <= 0) {
      return this.items;
    }
    return this.items.slice(startIdx);
  }

  @Computed
  get visibleThinkingItemCount(): number {
    let count: number = 0;
    const list: OrbitTimelineItemModel[] = this.visibleItems;
    for (let i = 0; i < list.length; i++) {
      if (list[i].itemType === 'assistant_thinking') {
        count += 1;
      }
    }
    return count;
  }

  @Computed
  get totalThinkingItemCount(): number {
    let count: number = 0;
    const list: OrbitTimelineItemModel[] = this.items;
    for (let i = 0; i < list.length; i++) {
      if (list[i].itemType === 'assistant_thinking') {
        count += 1;
      }
    }
    return count;
  }

  @Computed
  get summaryHeaderRowModifier(): StageStepHeaderRowModifier {
    const title: ResourceStr = this.isActive ? this.activeHeaderTitle : this.settledHeaderTitle;
    const a11yLabel: ResourceStr =
      typeof title === 'string' && this.isActive && this.liveElapsedLabel.length > 0
        ? `${title} ${this.liveElapsedLabel}`
        : title;
    const failCount: number = this.showFailureSuffix ? this.effectiveUnrecoveredCount : 0;
    return new StageStepHeaderRowModifier(a11yLabel, failCount);
  }

  @Computed
  get revealEarlierAccessibilityLabel(): Resource {
    return this.foldSlice.hiddenCount === 1
      ? $r('app.string.stage_show_earlier_step')
      : $r('app.string.stage_show_earlier_steps', this.foldSlice.hiddenCount);
  }

  @Computed
  get canHideEarlierSteps(): boolean {
    return (
      this.earlierStepsRevealed &&
      this.foldSlice.isCollapsible &&
      this.onHideEarlier !== NOOP_HIDE_EARLIER
    );
  }

  @Builder
  private renderSummaryHeaderContent() {
    if (this.isActive) {
      if (this.activeLiveToolItem !== null) {
        StageToolStepGlyph({
          spec: this.activeLiveToolIconSpec,
          iconSize: 13,
          iconColor: ORBIT_COLOR.iconSecondary,
          slotSize: TRACE_ICON_SLOT_VP
        })
          .opacity(!this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)
          .accessibilityLevel('no')
      } else {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: OrbitGlyph.BRAIN,
            iconSize: 13,
            iconColor: ORBIT_COLOR.fgMuted
          })
            .accessibilityLevel('no')
        }
        .width(TRACE_ICON_SLOT_VP)
        .height(TRACE_ICON_SLOT_VP)
        .flexShrink(0)
        .opacity(!this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)
        .accessibilityLevel('no')
      }
    } else if (this.isThoughtOnly) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: OrbitGlyph.BRAIN,
          iconSize: 13,
          iconColor: ORBIT_COLOR.fgMuted
        })
          .accessibilityLevel('no')
      }
      .width(TRACE_ICON_SLOT_VP)
      .height(TRACE_ICON_SLOT_VP)
      .flexShrink(0)
      .accessibilityLevel('no')
    } else if (this.hasUnrecoveredFailure) {
      StageToolStepGlyph({
        spec: STAGE_ALERT_ICON_SPEC,
        iconSize: 13,
        iconColor: ORBIT_COLOR.statusDanger,
        slotSize: TRACE_ICON_SLOT_VP
      })
        .accessibilityLevel('no')
    }

    Text(this.isActive ? this.activeHeaderTitle : this.settledHeaderTitle)
      .attributeModifier(
        orbitTextMeta(
          this.hasUnrecoveredFailure
            ? ORBIT_COLOR.statusDanger
            : (this.isActive ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted),
          FontWeight.Medium
        )
      )
      .fontFeature('"tnum" 1')
      .maxLines(1)
      .wordBreak(WordBreak.BREAK_ALL)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .flexShrink(1)
      .opacity(this.isActive && !this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)

    if (this.isActive && this.liveElapsedLabel.length > 0) {
      Text(this.liveElapsedLabel)
        .attributeModifier(STEP_LIVE_ELAPSED_MONO_MOD)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }

    if (this.showFailureSuffix) {
      Text('·') // i18n-ignore
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
        .flexShrink(0)
        .accessibilityLevel('no')
      Text($r('app.string.stage_failed_count_suffix', this.effectiveUnrecoveredCount))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Medium))
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }

    if (this.canExpandHeader) {
      OrbitDisclosureChevron({
        expanded: this.effectiveExpanded,
        iconSize: 12,
        slotSize: TRACE_ICON_SLOT_VP,
        iconColor: this.hasUnrecoveredFailure
          ? ORBIT_COLOR.statusDanger
          : ORBIT_COLOR.fgMuted
      })
        .accessibilityLevel('no')
    }
  }

  build() {
    if (this.items.length > 0) {
      Column({ space: 0 }) {
        if (this.showSummaryHeader) {
          Column() {
            if (this.canExpandHeader) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                this.renderSummaryHeaderContent()
              }
              .width('100%')
              .constraintSize({ minHeight: TRACE_HEADER_ROW_MIN_HEIGHT_VP })
              .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .attributeModifier(this.summaryHeaderRowModifier)
              .hoverEffect(HoverEffect.Highlight)
              .alignItems(VerticalAlign.Center)
              .accessibilityGroup(true)
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .accessibilityStateDescription(
                this.effectiveExpanded
                  ? $r('app.string.a11y_state_expanded')
                  : $r('app.string.a11y_state_collapsed')
              )
              .onClick((): void => {
                guardClickAgainstDrawerSwipe((): void => {
                  this.onToggleStepsExpanded(!this.effectiveExpanded);
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
            } else {
              Row({ space: OrbitTokens.SPACE_SM }) {
                this.renderSummaryHeaderContent()
              }
              .width('100%')
              .constraintSize({ minHeight: TRACE_HEADER_ROW_MIN_HEIGHT_VP })
              .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(Color.Transparent)
              .hoverEffect(HoverEffect.None)
              .hitTestBehavior(HitTestMode.None)
              .alignItems(VerticalAlign.Center)
            }
          }
          .width('100%')
          .onAppear((): void => {
            this.isHeaderAttached = true;
            this.syncShimmerAnimation();
          })
          .onDisAppear((): void => {
            this.clearReuseShimmerTimer();
            this.isHeaderAttached = false;
            this.stopShimmerAnimation(false);
          })
        }

        if (this.effectiveExpanded && this.canExpandHeader) {
          // ArkUI layout invariant: NEVER combine `.width('100%')` with horizontal `.margin({ left })`
          // on the same container (causes right-edge overflow clipping on child code boxes & icons).
          // Indent via outer `.padding({ left: 7 })` so the 1vp hairline rail centers under the 16vp icon slot.
          Column() {
            Column({ space: 0 }) {
              if (this.isSingleThoughtGroup && this.singleInlineThoughtText.length > 0) {
                Text(this.singleInlineThoughtText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                  .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                  .wordBreak(WordBreak.BREAK_WORD)
                  .copyOption(CopyOptions.LocalDevice)
                  .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
                  .width('100%')
              } else {
                if (this.foldSlice.hiddenCount > 0 && !this.earlierStepsRevealed) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Stack({ alignContent: Alignment.Center }) {
                      OrbitIcon({
                        icon: OrbitGlyph.CHEVRONS_UP_DOWN,
                        iconSize: 12,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                        .accessibilityLevel('no')
                    }
                    .width(TRACE_ICON_SLOT_VP)
                    .height(TRACE_ICON_SLOT_VP)
                    .flexShrink(0)
                    .accessibilityLevel('no')

                    Text(this.revealEarlierAccessibilityLabel)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                      .fontFeature('"tnum" 1')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .flexShrink(1)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
                  .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .attributeModifier(STEP_ROW_PRESS_BG_MOD)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilityText(this.revealEarlierAccessibilityLabel)
                  .accessibilityStateDescription($r('app.string.a11y_state_collapsed'))
                  .onClick((): void => {
                    guardClickAgainstDrawerSwipe((): void => {
                      this.onRevealEarlier();
                      this.store.triggerHapticPreset('selection');
                    });
                  }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                } else if (this.canHideEarlierSteps) {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Stack({ alignContent: Alignment.Center }) {
                      OrbitIcon({
                        icon: OrbitGlyph.CHEVRONS_UP_DOWN,
                        iconSize: 12,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                        .accessibilityLevel('no')
                    }
                    .width(TRACE_ICON_SLOT_VP)
                    .height(TRACE_ICON_SLOT_VP)
                    .flexShrink(0)
                    .accessibilityLevel('no')

                    Text($r('app.string.stage_hide_earlier_steps'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .flexShrink(1)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
                  .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .attributeModifier(STEP_ROW_PRESS_BG_MOD)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilityText($r('app.string.stage_hide_earlier_steps'))
                  .accessibilityStateDescription($r('app.string.a11y_state_expanded'))
                  .onClick((): void => {
                    guardClickAgainstDrawerSwipe((): void => {
                      this.onHideEarlier();
                      this.store.triggerHapticPreset('selection');
                    });
                  }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                }

                ForEach(
                  this.visibleItems,
                  (item: OrbitTimelineItemModel) => {
                    if (item.itemType === 'assistant_thinking') {
                      StageThinkingRow({
                        item: item,
                        isGroupActive: this.isActive,
                        thoughtDurationMs:
                          this.visibleThinkingItemCount === 1 && this.totalThinkingItemCount === 1
                            ? (item.durationMs > 0 ? item.durationMs : this.thoughtDurationMs)
                            : (item.durationMs > 0 ? item.durationMs : 0),
                        startedAtMs: this.startedAtMs
                      })
                    } else if (item.itemType === 'tool_call') {
                      StageToolRow({
                        item: item,
                        hostId: this.hostId,
                        agentId: this.agentId,
                        cwd: this.cwd,
                        crewHostId: this.crewHostId,
                        crewAgentId: this.crewAgentId
                      })
                    } else if (item.itemType === 'assistant_message') {
                      if (item.blocks.length > 0 || item.rawText.trim().length > 0) {
                        Column() {
                          RichMarkdownView({
                            modelBlocks: item.blocks,
                            fallbackText: item.rawText,
                            turnIndex: this.turnIndex,
                            hostId: this.hostId,
                            cwd: this.cwd,
                            isStreaming: this.isActive && item.streaming
                          })
                        }
                        .width('100%')
                        .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                        .alignItems(HorizontalAlign.Start)
                      }
                    } else if (item.itemType === 'agent_message') {
                      Column() {
                        StageAgentMessageCard({
                          item: item,
                          turnIndex: this.turnIndex,
                          hostId: this.hostId,
                          agentId: this.agentId,
                          cwd: this.cwd
                        })
                      }
                      .width('100%')
                      .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
                      .alignItems(HorizontalAlign.Start)
                    }
                  },
                  (item: OrbitTimelineItemModel): string => item.itemKey
                )
              }
            }
            .width('100%')
            .padding(
              this.showSummaryHeader
                ? { left: OrbitTokens.SPACE_MD, top: 0, bottom: 0 }
                : { left: 0 }
            )
            .border(
              this.showSummaryHeader
                ? { width: { left: 1 }, color: ORBIT_COLOR.hairline }
                : { width: 0 }
            )
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding(this.showSummaryHeader ? { left: 7 } : { left: 0 })
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .clip(true)
    }
  }
}
