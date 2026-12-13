import { describe, expect, it } from '@ohos/hypium';
import {
  AgentCardDto,
  PendingPlanApprovalDto,
  QuestionItemDto,
  SessionBackgroundTaskDto,
  SessionSubagentEntryDto,
  TimelineItemDto
} from '../../../main/ets/model/OrbitTypes';
import { OrbitComposerDraftBridge } from '../../../main/ets/model/OrbitCoreBridge';
import { OrbitComposerStore } from '../../../main/ets/model/stores/OrbitComposerStore';
import { OrbitStageSession } from '../../../main/ets/model/stores/OrbitStageStore';
import { OrbitHarmonyStore } from '../../../main/ets/model/OrbitHarmonyStore';
import { OrbitTimelineItemModel } from '../../../main/ets/model/viewmodels/OrbitStageModels';
import {
  buildDiagramLightboxHtml,
  buildMathLightboxHtml,
  buildTableLightboxHtml
} from '../../../main/ets/components/stage/OrbitLightboxHtml';
import { isDirectImagePreviewPath, parseStageLinkTarget } from '../../../main/ets/components/stage/StageLinkLogic';
import {
  INLINE_CODE_LEAD_PAD,
  INLINE_CODE_TRAIL_PAD,
  stripInlineCodePadding
} from '../../../main/ets/components/stage/OrbitStyledTextCache';
import { isLongPromptHeuristic } from '../../../main/ets/components/stage/StagePromptLogic';
import {
  QuestionDraftCoordinator,
  updateQuestionOptionSelection
} from '../../../main/ets/components/stage/DecisionDockLogic';
import {
  isAgentCardForegroundRunning,
  resolveStageBottomFeatherHeightVp,
  resolveStageBottomFeatherStops,
  resolveStageFooterSpacerHeightVp,
  summarizeStageActiveSubagents,
  summarizeStageActivityWave
} from '../../../main/ets/components/stage/StageActivityWaveLogic';
import { detectActiveTriggerAtCaret } from '../../../main/ets/components/composer/ComposerDispatchLogic';
import { shouldConfirmGoalDismiss } from '../../../main/ets/components/composer/ComposerGoalShelfModel';
import {
  resolveTopBarDisplayModel,
  resolveTopBarSubtitleParts
} from '../../../main/ets/components/shell/TopBarDisplayModel';
import {
  handleOrbitHorizontalWillScroll,
  notifyOrbitDrawerSheetDismissed,
  orbitDrawerHorizontalScrollArbiter
} from '../../../main/ets/components/shell/DrawerGestureLogic';

class AuditFakeDraftBridge implements OrbitComposerDraftBridge {
  private readonly store: Map<string, string> = new Map<string, string>();

  public getComposerDraftJson(draftKey: string): string | null {
    const value = this.store.get(draftKey);
    return value !== undefined ? value : null;
  }

  public setComposerDraft(draftKey: string, draftJson: string): void {
    this.store.set(draftKey, draftJson);
  }

  public deleteComposerDraft(draftKey: string): void {
    this.store.delete(draftKey);
  }
}

export default function orbitConversationAuditTest(): void {
  describe('OrbitConversationAuditSuite', () => {
    it('filters plan_approval and matching request_id out of pendingPermissions (P0-03)', 0, () => {
      const session = new OrbitStageSession('host-1', 'agent-1');
      const plan: PendingPlanApprovalDto = {
        seq: 10,
        request_id: 'plan-req-1',
        title: 'Review plan',
        plan_markdown: '# Plan\n- Step 1'
      };
      session.pendingPlanApproval = plan;

      const items: TimelineItemDto[] = [
        {
          item_type: 'permission_request',
          seq: 10,
          request_id: 'plan-req-1',
          title: 'Duplicate plan gate'
        },
        {
          item_type: 'plan_approval',
          seq: 11,
          request_id: 'plan-req-2',
          title: 'Plan approval item type'
        },
        {
          item_type: 'permission_request',
          seq: 12,
          request_id: 'shell-req-1',
          title: 'Run cargo test',
          allowed_decisions: ['allow_once', 'deny']
        }
      ];
      session.applyPendingPermissions(items);
      expect(session.pendingPermissions.length).assertEqual(1);
      expect(session.pendingPermissions[0].requestId).assertEqual('shell-req-1');
    });

    it('builds offline CSP lightbox HTML for diagram, math, and sticky capped tables (P0-06 & P1-16)', 0, () => {
      const diagramHtml = buildDiagramLightboxHtml(
        '<svg><text>#1 100% 中文</text></svg>',
        false,
        24
      );
      expect(diagramHtml).assertContain('Content-Security-Policy');
      expect(diagramHtml).assertContain('#1 100% 中文');

      const mathHtml = buildMathLightboxHtml('a + b = 100%', '<math><mi>x</mi></math>', true, 20);
      expect(mathHtml).assertContain('Content-Security-Policy');
      expect(mathHtml).assertContain('<math><mi>x</mi></math>');

      const tableHtml = buildTableLightboxHtml(
        ['场景 <A&B>', '路径 #1'],
        [['测试 100% 中文', 'docs/INDEX.md']],
        ['left', 'left'],
        false,
        28
      );
      expect(tableHtml).assertContain('Content-Security-Policy');
      expect(tableHtml).assertContain('max-width: min(44vw, 220px)');
      expect(tableHtml).assertContain('场景 &lt;A&amp;B&gt;');
      expect(tableHtml).assertContain('路径 #1');
      expect(tableHtml).assertContain('测试 100% 中文');
      expect(tableHtml).assertContain('padding: 12px 16px 44px 16px');
    });

    it('filters desktop_only slash commands while keeping /fork and /goal (P0-10)', 0, () => {
      const store = OrbitHarmonyStore.getInstance();
      const prev = store.slashCommands;
      try {
        store.slashCommands = [
          {
            id: 'fork',
            command: '/fork',
            label: 'Fork',
            description: 'Fork conversation',
            shortcut_key: null,
            icon_key: 'git_branch',
            keywords: ['branch'],
            desktop_only: false
          },
          {
            id: 'goal',
            command: '/goal',
            label: 'Goal',
            description: 'Run autonomous goal',
            shortcut_key: null,
            icon_key: 'target',
            keywords: ['loop'],
            desktop_only: false
          },
          {
            id: 'desktop_secret',
            command: '/desktop-only',
            label: 'Desktop Only',
            description: 'Hidden on phone',
            shortcut_key: null,
            icon_key: 'monitor',
            keywords: [],
            desktop_only: true
          }
        ];
        const filtered = store.filterSlashCommands('');
        expect(filtered.length).assertEqual(2);
        expect(filtered[0].id).assertEqual('fork');
        expect(filtered[1].id).assertEqual('goal');
      } finally {
        store.slashCommands = prev;
      }
    });

    it('parses file line ranges, case-insensitive localhost file URIs, and rejects spaced schemes (P1-12)', 0, () => {
      const lRange = parseStageLinkTarget('src/app.ets:L10-L20');
      expect(lRange !== null).assertTrue();
      expect(lRange?.kind ?? '').assertEqual('file');
      expect(lRange?.rawPath ?? '').assertEqual('src/app.ets');
      expect(lRange?.startLine ?? -1).assertEqual(10);
      expect(lRange?.endLine ?? -1).assertEqual(20);

      const colRange = parseStageLinkTarget('src/app.ets:12:4-18:9');
      expect(colRange !== null).assertTrue();
      expect(colRange?.startLine ?? -1).assertEqual(12);
      expect(colRange?.endLine ?? -1).assertEqual(18);

      const localhostUri = parseStageLinkTarget('file://LOCALHOST/Users/dev/notes.md');
      expect(localhostUri !== null).assertTrue();
      expect(localhostUri?.kind ?? '').assertEqual('file');
      expect(localhostUri?.rawPath ?? '').assertEqual('/Users/dev/notes.md');

      const trailingSpace = parseStageLinkTarget('file:///tmp/dir/trailing%20');
      expect(trailingSpace !== null).assertTrue();
      expect(trailingSpace?.rawPath ?? '').assertEqual('/tmp/dir/trailing ');

      const badScheme = parseStageLinkTarget('foo:// bar');
      expect(badScheme === null).assertTrue();
      expect(parseStageLinkTarget('foo:// ') === null).assertTrue();

      expect(isDirectImagePreviewPath('screenshots/home.PNG')).assertTrue();
      expect(isDirectImagePreviewPath('assets/preview.webp?v=2')).assertTrue();
      expect(isDirectImagePreviewPath('docs/photo.jpeg#L1')).assertTrue();
      expect(isDirectImagePreviewPath('icons/logo.svg')).assertFalse();
      expect(isDirectImagePreviewPath('src/app.ets')).assertFalse();
      expect(isDirectImagePreviewPath('')).assertFalse();
    });

    it('strips both leading NNBSP and trailing thin-space inline code padding (P1-11)', 0, () => {
      const padded = `运行 ${INLINE_CODE_LEAD_PAD}cargo test${INLINE_CODE_TRAIL_PAD} 通过`;
      expect(stripInlineCodePadding(padded)).assertEqual('运行 cargo test 通过');
    });

    it('weights CJK characters and font scale in isLongPromptHeuristic (M3 #5)', 0, () => {
      const cjkSample = '请帮我全面排查鸿蒙对话页面的滚动条边界与性能瓶颈问题。'.repeat(4);
      expect(isLongPromptHeuristic('短提示', 390, 1.0)).assertFalse();
      expect(isLongPromptHeuristic(cjkSample, 360, 1.0)).assertTrue();
      const mediumAscii = 'Check layout alignment across sidebar and stage. '.repeat(3);
      expect(isLongPromptHeuristic(mediumAscii, 390, 1.0)).assertFalse();
      expect(isLongPromptHeuristic(mediumAscii, 390, 1.8)).assertTrue();
    });

    it('toggles single-select question option off and respects clearSingleSelectCustom flag (P1-37)', 0, () => {
      const scope = QuestionDraftCoordinator.scopePrefix('h1', 'a1');
      const selectedA = updateQuestionOptionSelection([], scope, 'req-1', 'q1', 'A', false);
      expect(selectedA.length).assertEqual(1);
      expect(selectedA[0]).assertEqual(`${scope}::req-1::q1::A`);

      const replacedB = updateQuestionOptionSelection(selectedA, scope, 'req-1', 'q1', 'B', false);
      expect(replacedB.length).assertEqual(1);
      expect(replacedB[0]).assertEqual(`${scope}::req-1::q1::B`);

      const toggledOff = updateQuestionOptionSelection(replacedB, scope, 'req-1', 'q1', 'B', false);
      expect(toggledOff.length).assertEqual(0);

      const q: QuestionItemDto = {
        id: 'q1',
        header: 'Scope',
        question: 'Pick one',
        options: ['Option A', 'Option B'],
        is_multi_select: false
      };
      const coord = new QuestionDraftCoordinator();
      coord.getOrCreateCustomDraft(scope, 'req-1', 'q1').text = 'custom note';
      coord.selectOption(scope, 'req-1', q, 'Option A');
      expect(coord.getExistingCustomDraft(scope, 'req-1', 'q1')?.text ?? '').assertEqual('custom note');

      coord.selectOption(scope, 'req-1', q, 'Option B', true);
      expect(coord.getExistingCustomDraft(scope, 'req-1', 'q1')?.text ?? '').assertEqual('');
    });

    it('triggers @ mentions after CJK/punctuation without spaces while ignoring emails and paths (M6 #20)', 0, () => {
      const cjk = detectActiveTriggerAtCaret('帮我看看@file', 9, true);
      expect(cjk !== null).assertTrue();
      expect(cjk?.kind ?? '').assertEqual('mention');
      expect(cjk?.query ?? '').assertEqual('file');

      const punct = detectActiveTriggerAtCaret('检查（@AGENTS', 10, true);
      expect(punct !== null).assertTrue();
      expect(punct?.kind ?? '').assertEqual('mention');
      expect(punct?.query ?? '').assertEqual('agents');

      expect(detectActiveTriggerAtCaret('foo@bar.com', 11, true) === null).assertTrue();
      expect(detectActiveTriggerAtCaret('path/@foo', 9, true) === null).assertTrue();
      expect(detectActiveTriggerAtCaret('\\@foo', 5, true) === null).assertTrue();
    });

    it('progressively truncates oversized >128KB drafts instead of wiping them (P1-35)', 0, () => {
      const bridge = new AuditFakeDraftBridge();
      const nowMs = 1700000100000;
      const store = new OrbitComposerStore();
      store.bindBridge(bridge);
      store.hydrate(nowMs);
      store.setActiveScope('h1', 'a1', nowMs);

      const huge = 'KEEP_PREFIX_' + '中'.repeat(70000);
      store.setText(huge);
      expect(store.flushNow(nowMs + 100)).assertTrue();
      const truncated = store.consumeLastSanitizeTruncated();
      expect(truncated).assertTrue();
      expect(store.consumeLastSanitizeTruncated()).assertFalse();
      store.dispose();

      const reloaded = new OrbitComposerStore();
      reloaded.bindBridge(bridge);
      reloaded.hydrate(nowMs + 200);
      reloaded.setActiveScope('h1', 'a1', nowMs + 200);
      expect(reloaded.text.startsWith('KEEP_PREFIX_')).assertTrue();
      expect(reloaded.text.length > 1000).assertTrue();
      expect(reloaded.text.length < huge.length).assertTrue();
      reloaded.dispose();
    });

    it('enables scroll divider on draft/unpaired and disambiguates colliding host labels (M5 #8/#15)', 0, () => {
      const unpaired = resolveTopBarDisplayModel({
        hasPairedHosts: false,
        isShowingPaSetup: false,
        isPersonalAgentSession: false,
        isDraft: false,
        currentAgentTitle: '',
        activeCwd: '',
        hostName: '',
        hostCount: 0,
        isConnectionHealthy: false,
        connectionState: 'offline',
        viaSshTunnel: false,
        gitBranch: ''
      });
      expect(unpaired.allowsScrollDivider).assertTrue();

      const model = resolveTopBarDisplayModel({
        hasPairedHosts: true,
        isShowingPaSetup: false,
        isPersonalAgentSession: false,
        isDraft: false,
        currentAgentTitle: 'Deploy',
        activeCwd: '/srv/orbit',
        hostName: 'web.prod.example.com',
        hostCount: 2,
        isConnectionHealthy: true,
        connectionState: 'online_direct',
        viaSshTunnel: false,
        gitBranch: 'main'
      });
      const parts = resolveTopBarSubtitleParts(model, [
        'web.prod.example.com',
        'web.staging.example.com'
      ]);
      expect(parts.leadingText).assertContain('prod');
    });

    it('locks horizontal scroll while compact drawer swipe is active unless ignoreDrawerArbiter is set (P1-17)', 0, () => {
      const scroller = new Scroller();
      try {
        orbitDrawerHorizontalScrollArbiter.setDrawerSwipeActive(true);
        const locked = handleOrbitHorizontalWillScroll(
          16,
          ScrollState.Scroll,
          ScrollSource.DRAG,
          scroller
        );
        expect(locked !== undefined).assertTrue();
        if (locked !== undefined) {
          const offset: OffsetResult = locked as OffsetResult;
          expect(offset.xOffset).assertEqual(0);
          expect(offset.yOffset).assertEqual(0);
        }

        const bypassed = handleOrbitHorizontalWillScroll(
          16,
          ScrollState.Scroll,
          ScrollSource.DRAG,
          scroller,
          false,
          true
        );
        expect(bypassed === undefined).assertTrue();
      } finally {
        orbitDrawerHorizontalScrollArbiter.setDrawerSwipeActive(false);
        notifyOrbitDrawerSheetDismissed();
      }
    });

    it('confirms dismiss only for active or paused goals and computes item durationMs (M7 #16 & M4)', 0, () => {
      expect(shouldConfirmGoalDismiss('running')).assertTrue();
      expect(shouldConfirmGoalDismiss('verifying')).assertTrue();
      expect(shouldConfirmGoalDismiss('paused')).assertTrue();
      expect(shouldConfirmGoalDismiss('succeeded')).assertFalse();
      expect(shouldConfirmGoalDismiss('failed')).assertFalse();
      expect(shouldConfirmGoalDismiss('cancelled')).assertFalse();

      const item = new OrbitTimelineItemModel({
        item_type: 'tool_call',
        seq: 1,
        title: 'Run tests',
        dispatched_at_ms: 1000,
        settled_at_ms: 4250
      });
      expect(item.durationMs).assertEqual(3250);
      expect(item.userDetailExpandState).assertEqual(0);
      expect(item.promptExpanded).assertFalse();
    });

    it('keeps Stage bottom spacer and feather veil compact above floating Composer without 148vp floor', 0, () => {
      // Hover mode / no floating dock
      expect(resolveStageFooterSpacerHeightVp(0)).assertEqual(20);
      expect(resolveStageBottomFeatherHeightVp(0)).assertEqual(0);

      // Keyboard-open compact dock (~112vp including OmniComposer 8vp top pad) must NOT jump to 148vp
      expect(resolveStageFooterSpacerHeightVp(112)).assertEqual(120);
      expect(resolveStageBottomFeatherHeightVp(112)).assertEqual(120);

      // Standard phone dock (~140vp) reserves exactly +8vp overhang above dock top pad (= 16vp above card border)
      expect(resolveStageFooterSpacerHeightVp(140)).assertEqual(148);
      expect(resolveStageBottomFeatherHeightVp(140)).assertEqual(148);

      const stops = resolveStageBottomFeatherStops(140);
      expect(stops.tail22 > 0 && stops.tail22 < stops.mid56).assertTrue();
      expect(stops.mid56 < stops.edge84).assertTrue();
      expect(stops.edge84 < stops.body96 && stops.body96 < 1.0).assertTrue();
    });

    it('projects live subagents, insights background tasks, timers, hints, and foreground suppression in StageActivityWave', 0, () => {
      const makeCard = (
        activityState: string,
        bgWaiting: number,
        subWaiting: number,
        timerWaiting: number,
        hasBg: boolean,
        hasSubs: boolean
      ): AgentCardDto => {
        return {
          agent_id: 'ag_parent',
          workspace_id: 'ws_1',
          cwd: '/repo',
          title: 'Parent',
          provider: 'claude_code',
          provider_label: 'Claude Code',
          model: 'claude-sonnet-4-6',
          effort: null,
          mode: 'auto',
          status: { state: activityState === 'working' ? 'running' : 'waiting' },
          activity_state: activityState,
          status_label: 'Waiting',
          is_running: activityState === 'working',
          is_foreground_running: activityState === 'working',
          is_background_waiting: bgWaiting > 0,
          has_background_tasks: hasBg,
          has_running_subagents: hasSubs,
          has_armed_timers: timerWaiting > 0,
          waiting_on: {
            timers: timerWaiting,
            subagents: subWaiting,
            background_tasks: bgWaiting,
            goals: 0
          },
          is_awaiting_permission: false,
          parent_agent_id: null,
          latest_seq: 12,
          updated_at_rfc3339: '2026-12-12T00:00:00Z'
        };
      };

      const runningSub: SessionSubagentEntryDto = {
        id: 'sub_1',
        role: 'Code Reviewer',
        prompt_preview: 'Inspect diff',
        status: 'running',
        child_agent_id: 'ag_child_1',
        last_seq: 5
      };
      const awaitingSub: SessionSubagentEntryDto = {
        id: 'sub_2',
        role: 'Deploy Bot',
        prompt_preview: 'Run deploy',
        status: 'awaiting_permission',
        child_agent_id: 'ag_child_2',
        last_seq: 6
      };
      const shellTask: SessionBackgroundTaskDto = {
        id: 'bg_shell_1',
        kind: 'shell',
        title: 'cargo test --workspace',
        subtitle: 'Running',
        status: 'running',
        command: 'cargo test --workspace'
      };
      const completedShellTask: SessionBackgroundTaskDto = {
        id: 'bg_shell_done',
        kind: 'shell',
        title: 'finished task',
        subtitle: 'Completed',
        status: 'completed',
        command: 'echo ok'
      };
      const concreteTimer: SessionBackgroundTaskDto = {
        id: 'timer_1',
        kind: 'timer',
        title: 'Check CI in 5m',
        subtitle: 'Waiting',
        status: 'running',
        command: null
      };
      const syntheticTimerWakeup: SessionBackgroundTaskDto = {
        id: 'wakeup:ag_parent',
        kind: 'wakeup',
        title: 'Waiting for 3 timers',
        subtitle: 'Waiting for timer',
        status: 'running',
        command: null
      };

      // Passive waiting activity_state is NOT foreground running
      const waitingCard = makeCard('waiting_for_subagent', 0, 1, 0, false, true);
      expect(isAgentCardForegroundRunning(waitingCard)).assertFalse();
      expect(isAgentCardForegroundRunning(makeCard('working', 0, 0, 0, false, false))).assertTrue();

      // Combined running subagent + running background task from insights.background_tasks
      const combined = summarizeStageActivityWave({
        subagents: [runningSub],
        backgroundTasks: [shellTask, completedShellTask],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: waitingCard
      });
      expect(combined.hasContent).assertTrue();
      expect(combined.isWarning).assertFalse();
      expect(combined.runningSubagentCount).assertEqual(1);
      expect(combined.backgroundTaskCount).assertEqual(1);
      expect(combined.parts.length).assertEqual(2);
      expect(combined.parts[0].kind).assertEqual('running_subagents');
      expect(combined.parts[1].kind).assertEqual('background_tasks');
      expect(combined.secondaryHint === null).assertTrue();

      // Single running background task surfaces concise secondaryHint (Desktop parity)
      const singleBg = summarizeStageActivityWave({
        subagents: [],
        backgroundTasks: [shellTask],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_background_task', 1, 0, 0, true, false)
      });
      expect(singleBg.hasContent).assertTrue();
      expect(singleBg.backgroundTaskCount).assertEqual(1);
      expect(singleBg.secondaryHint ?? '').assertEqual('cargo test --workspace');
      expect(singleBg.primarySection).assertEqual('tasks');

      // Foreground running suppresses non-blocking items, but awaiting_permission subagents surface immediately
      const fgSuppressed = summarizeStageActivityWave({
        subagents: [runningSub],
        backgroundTasks: [shellTask],
        armedConditionalTimersCount: 2,
        hasStandaloneActiveGoal: true,
        isForegroundRunning: true,
        agentCard: makeCard('working', 1, 1, 2, true, true)
      });
      expect(fgSuppressed.hasContent).assertFalse();

      const fgAwaiting = summarizeStageActivityWave({
        subagents: [awaitingSub, runningSub],
        backgroundTasks: [shellTask],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: true,
        agentCard: makeCard('working', 1, 2, 0, true, true)
      });
      expect(fgAwaiting.hasContent).assertTrue();
      expect(fgAwaiting.isWarning).assertTrue();
      expect(fgAwaiting.awaitingSubagentCount).assertEqual(1);
      expect(fgAwaiting.runningSubagentCount).assertEqual(0);
      expect(fgAwaiting.parts.length).assertEqual(1);
      expect(fgAwaiting.parts[0].kind).assertEqual('awaiting_subagents');

      // Awaiting subagent does NOT get double-counted as running via waiting_on.subagents
      const awaitingNoDoubleCount = summarizeStageActivityWave({
        subagents: [awaitingSub],
        backgroundTasks: [],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_subagent', 0, 1, 0, false, true)
      });
      expect(awaitingNoDoubleCount.awaitingSubagentCount).assertEqual(1);
      expect(awaitingNoDoubleCount.runningSubagentCount).assertEqual(0);
      expect(awaitingNoDoubleCount.hasNormalPart).assertFalse();
      expect(awaitingNoDoubleCount.soleActiveSubagent?.id ?? '').assertEqual('sub_2');
      expect(awaitingNoDoubleCount.parts.length).assertEqual(1);

      // Desktop parity: only 'running' / 'awaiting_permission' subagents count (not 'waiting'/'paused');
      // stale agentCard.waiting_on counts never inflate counts or drop single-task secondaryHint.
      const waitingSub: SessionSubagentEntryDto = {
        id: 'sub_wait',
        role: 'Idle Helper',
        prompt_preview: 'Done',
        status: 'waiting',
        child_agent_id: 'ag_child_wait',
        last_seq: 7
      };
      const activeSubSummary = summarizeStageActiveSubagents([waitingSub, runningSub]);
      expect(activeSubSummary.runningCount).assertEqual(1);
      expect(activeSubSummary.awaitingCount).assertEqual(0);
      expect(activeSubSummary.soleActive?.id ?? '').assertEqual('sub_1');

      const staleWaitingOnIgnored = summarizeStageActivityWave({
        subagents: [waitingSub],
        backgroundTasks: [shellTask],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_background_task', 3, 2, 1, true, true)
      });
      expect(staleWaitingOnIgnored.runningSubagentCount).assertEqual(0);
      expect(staleWaitingOnIgnored.backgroundTaskCount).assertEqual(1);
      expect(staleWaitingOnIgnored.armedTimerCount).assertEqual(0);
      expect(staleWaitingOnIgnored.secondaryHint ?? '').assertEqual('cargo test --workspace');

      // Mixed warning + normal keeps both isWarning and hasNormalPart true (matching Desktop per-part shimmer)
      const mixedWarningAndRunning = summarizeStageActivityWave({
        subagents: [awaitingSub, runningSub],
        backgroundTasks: [],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_subagent', 0, 2, 0, false, true)
      });
      expect(mixedWarningAndRunning.isWarning).assertTrue();
      expect(mixedWarningAndRunning.hasNormalPart).assertTrue();
      expect(mixedWarningAndRunning.soleActiveSubagent === null).assertTrue();
      expect(mixedWarningAndRunning.parts.length).assertEqual(2);

      // Provider-native timers (deduped concrete timers + synthetic wakeup fallback) do NOT leak into bgCount
      const timerDedupe = summarizeStageActivityWave({
        subagents: [],
        backgroundTasks: [concreteTimer, concreteTimer],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_timer', 0, 0, 1, false, false)
      });
      expect(timerDedupe.backgroundTaskCount).assertEqual(0);
      expect(timerDedupe.armedTimerCount).assertEqual(1);
      expect(timerDedupe.secondaryHint ?? '').assertEqual('Check CI in 5m');

      const wakeupTimers = summarizeStageActivityWave({
        subagents: [],
        backgroundTasks: [syntheticTimerWakeup],
        armedConditionalTimersCount: 1,
        hasStandaloneActiveGoal: false,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_timer', 0, 0, 0, false, false)
      });
      expect(wakeupTimers.backgroundTaskCount).assertEqual(0);
      expect(wakeupTimers.armedTimerCount).assertEqual(4);

      // Standalone goal surfaces only when no higher-priority async activity exists
      const goalOnly = summarizeStageActivityWave({
        subagents: [],
        backgroundTasks: [],
        armedConditionalTimersCount: 0,
        hasStandaloneActiveGoal: true,
        isForegroundRunning: false,
        agentCard: makeCard('waiting_for_goal', 0, 0, 0, false, false)
      });
      expect(goalOnly.hasContent).assertTrue();
      expect(goalOnly.hasGoal).assertTrue();
      expect(goalOnly.parts.length).assertEqual(1);
      expect(goalOnly.parts[0].kind).assertEqual('goal');
    });
  });
}
