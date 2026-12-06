import { describe, expect, it } from '@ohos/hypium';
import {
  PendingPlanApprovalDto,
  QuestionItemDto,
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
import { parseStageLinkTarget } from '../../../main/ets/components/stage/StageLinkLogic';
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
  });
}
