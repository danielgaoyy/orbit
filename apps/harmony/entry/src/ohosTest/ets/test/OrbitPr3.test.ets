import { describe, expect, it } from '@ohos/hypium';
import caretVectorsFixture from './composer-caret-vectors.json';
import {
  ControlOperationItemDto,
  ControlOperationStatusDto,
  GoalRunRecordDto,
  QuestionItemDto,
  RichBlockDto,
  StageTurnDto,
  TimelineItemDto,
  TurnFoldHintDto,
  TurnWorkCountsDto,
  WorkspaceFileViewDto
} from '../../../main/ets/model/OrbitTypes';
import {
  OrbitRichBlockModel,
  OrbitStageTurnModel,
  OrbitTimelineItemModel,
  computeRichBlockContentSig,
  extractQuotedSourceText,
  resolveInlineMathCapsulePiece
} from '../../../main/ets/model/viewmodels/OrbitStageModels';
import { projectTurnToStageRows } from '../../../main/ets/model/viewmodels/OrbitStageRows';
import {
  ActiveTurnAgentStatusInput,
  StepItemSummaryInput,
  filterVisibleDisplaySegments,
  findTrailingUnrecoveredFailureStartFromSummaries,
  hasStreamingAssistantMessage,
  hasVisibleTurnBody,
  isAgentMessageVisible,
  isCompactionMarkerTurn,
  isHiddenWakeupLabel,
  isLiveCompactionSegment,
  reconcileEarlierStepsRevealOnAnchorChange,
  resolveActiveTurnKeyFromState,
  resolveAgentVisibility,
  resolveStepFoldCounts,
  resolveTurnFooterModel,
  resolveTurnForkUpToSeq,
  shouldAutoExpandToolRow
} from '../../../main/ets/components/stage/StageFoldLogic';
import {
  separatePromptBadges,
  stripDuplicatedLeadingDirective
} from '../../../main/ets/components/stage/StagePromptLogic';
import {
  parseStageLinkTarget,
  resolveStageFileLinkPath
} from '../../../main/ets/components/stage/StageLinkLogic';
import { resolveCompactSidePanelTitle } from '../../../main/ets/components/panel/OrbitSidePanelContainer';
import {
  ORBIT_CODE_HIGHLIGHT_PAGE_LINES,
  OrbitVirtualCodeDataSource,
  clipSafeUtf16,
  splitCodeContentToLines
} from '../../../main/ets/components/panel/OrbitVirtualCodeDataSource';
import { ORBIT_SHEET_NESTED_SCROLL } from '../../../main/ets/theme/OrbitTokens';
import {
  clearPromptImageCacheForTests,
  getCachedPromptImage,
  invalidatePromptImageCacheEntry,
  loadPromptImage,
  lookupRecentSentTurnImage,
  recordRecentSentTurnImages,
  resolveWorkspaceImageDataUri,
  seedPromptImagePreview
} from '../../../main/ets/components/stage/OrbitPromptImageCache';
import { buildMathLightboxHtml } from '../../../main/ets/components/stage/OrbitLightboxHtml';
import {
  OrbitCustomAnswerDraftModel,
  QuestionDraftCoordinator,
  areAllQuestionsAnswered,
  updateQuestionOptionSelection
} from '../../../main/ets/components/stage/DecisionDockLogic';
import {
  DIAGRAM_SVG_CACHE_MAX_ENTRIES,
  DiagramCacheLru,
  computeSha1Hex,
  reconcileDiskSvgFiles
} from '../../../main/ets/components/stage/DiagramSvgCache';
import {
  GOAL_SUCCEEDED_AUTO_DISMISS_MS,
  GoalReadStartSnapshot,
  GoalShelfState,
  GoalTailTurnSnapshot,
  PendingServerGoalCandidate,
  addDismissedGoalId,
  applyPendingServerGoalOnWriteFailure,
  createInitialGoalShelfState,
  detectNewTurnAppendedForScope,
  mergeGoalRunsPreservingNewerWrites,
  reconcileGoalShelf,
  resolveGoalElapsedSecs
} from '../../../main/ets/components/composer/ComposerGoalShelfModel';
import {
  buildCrossDeviceUniqueQueueId,
  createInitialComposerCaretState,
  detectActiveTriggerKind,
  generateRandomHexNonce,
  isAgentBackgroundWaiting,
  mergeComposerTextParts,
  reconcileComposerCaretOnChange,
  reconcileComposerCaretOnSelection,
  reconcileServerQueueMirrorItem,
  resolveContextOccupancyLevel,
  resolveHarmonyComposerRightAction,
  resolvePromptDispatchMode,
  rollbackQueueOrderPreservingNewItems,
  shouldShowLocalQueueMirrorItem,
  shouldSubmitOnComposerEnterKey
} from '../../../main/ets/components/composer/ComposerDispatchLogic';
import { OrbitHarmonyStore } from '../../../main/ets/model/OrbitHarmonyStore';
import {
  OrbitSerializedSheetHost,
  syncCompactSidePanelSheetHost
} from '../../../main/ets/model/stores/OrbitShellStore';
import { OrbitSidePanelKind, OrbitSidePanelTab } from '../../../main/ets/model/stores/OrbitSidePanelStore';

function emptyWorkCounts(): TurnWorkCountsDto {
  return {
    edited_file_count: 0,
    created_file_count: 0,
    command_count: 0,
    read_file_count: 0,
    search_count: 0,
    subagent_count: 0,
    mcp_server_count: 0,
    other_tool_count: 0,
    thought_count: 0,
    narration_count: 0,
    action_steps: 0,
    total_steps: 0,
    failed_count: 0,
    denied_count: 0,
    unrecovered_failure_count: 0,
    additions: 0,
    deletions: 0
  };
}

function makeGoal(
  id: string,
  status: string,
  startedAtMs: number,
  updatedAtMs: number,
  finishedAtMs: number | null,
  activeDurationSecs?: number
): GoalRunRecordDto {
  return {
    goal_id: id,
    agent_id: 'agent-1',
    workspace_id: 'ws-1',
    objective: `Objective ${id}`,
    criteria: [
      { id: 'c1', label: 'Build passes', passed: status === 'succeeded' },
      { id: 'c2', label: 'Tests pass', passed: status === 'succeeded' }
    ],
    verify_command: 'cargo test',
    max_iterations: 5,
    current_iteration: 1,
    max_duration_secs: 1800,
    status: status,
    active_duration_secs: activeDurationSecs,
    started_at_ms: startedAtMs,
    updated_at_ms: updatedAtMs,
    finished_at_ms: finishedAtMs
  };
}

function makeFoldHint(
  hiddenCount: number,
  trailingFailureStart: number | null,
  isWorkedOnly: boolean = false
): TurnFoldHintDto {
  return {
    threshold: 12,
    recent_visible: 8,
    hidden_count: hiddenCount,
    is_worked_only_foldable: isWorkedOnly,
    trailing_failure_start: trailingFailureStart
  };
}

function makeToolItems(count: number, startSeq: number, lastStatus: string): TimelineItemDto[] {
  const out: TimelineItemDto[] = [];
  for (let i = 0; i < count; i++) {
    out.push({
      item_type: 'tool_call',
      seq: startSeq + i,
      call_id: `call-${startSeq + i}`,
      status: i === count - 1 ? lastStatus : 'completed',
      summary_title: `Step ${i}`,
      timestamp_ms: (startSeq + i) * 1000
    });
  }
  return out;
}

export default function orbitPr3Test(): void {
  describe('OrbitPr3StageAndComposer', () => {
    it('stageFoldThresholds', 0, () => {
      const s11 = resolveStepFoldCounts(11, makeFoldHint(0, null), false);
      expect(s11.isCollapsible).assertFalse();
      expect(s11.hiddenCount).assertEqual(0);
      expect(s11.startIndex).assertEqual(0);

      const s12 = resolveStepFoldCounts(12, makeFoldHint(0, null), false);
      expect(s12.isCollapsible).assertFalse();
      expect(s12.hiddenCount).assertEqual(0);

      const s13 = resolveStepFoldCounts(13, makeFoldHint(5, null), false);
      expect(s13.isCollapsible).assertTrue();
      expect(s13.hiddenCount).assertEqual(5);
      expect(s13.startIndex).assertEqual(5);

      const s25Collapsed = resolveStepFoldCounts(25, makeFoldHint(17, null), false);
      expect(s25Collapsed.hiddenCount).assertEqual(17);
      const s25Revealed = resolveStepFoldCounts(25, makeFoldHint(17, null), true);
      expect(s25Revealed.hiddenCount).assertEqual(0);
      expect(s25Revealed.startIndex).assertEqual(0);

      expect(reconcileEarlierStepsRevealOnAnchorChange(0, 42, true)).assertTrue();
      expect(reconcileEarlierStepsRevealOnAnchorChange(42, 42, true)).assertTrue();
      expect(reconcileEarlierStepsRevealOnAnchorChange(42, 10, true)).assertFalse();
      expect(reconcileEarlierStepsRevealOnAnchorChange(42, 0, true)).assertFalse();
      expect(reconcileEarlierStepsRevealOnAnchorChange(0, 42, false)).assertFalse();

      expect(isLiveCompactionSegment('compact-live-5', 'Compacting context…')).assertTrue();
      expect(isLiveCompactionSegment('compact-6', 'Compacting context...')).assertTrue();
      expect(isLiveCompactionSegment('compact-7', 'Context compacted automatically')).assertFalse();

      // Long-running active turn without recent visible progress must NOT emit any stall banner row,
      // and active compact-live-* segments project as 'compacting' (omitted when inactive).
      const longRunningLiveTurn = new OrbitStageTurnModel({
        key: 'turn-long-running',
        turn_index: 0,
        anchor_seq: 1,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: '',
        work_summary_live_label: 'Working…',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [
          { kind: 'compaction', key: 'compact-live-9', label: 'Compacting context…' }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: true,
        started_at_ms: 1_000,
        completed_at_ms: null,
        latest_activity_ms: 200_000,
        latest_visible_progress_ms: 10_000
      });
      const activeRows = projectTurnToStageRows(longRunningLiveTurn, {
        turnListIndex: 0,
        isTurnActive: true,
        isLastTurn: true,
        canForkSession: false,
        loadingOlderAtTop: false
      });
      expect(activeRows.filter((r) => r.dividerSubKind === 'compacting').length).assertEqual(1);
      expect(activeRows.every((r) => r.rowKey !== 'turn-long-running:stall')).assertTrue();

      const settledOrphanRows = projectTurnToStageRows(longRunningLiveTurn, {
        turnListIndex: 0,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: false,
        loadingOlderAtTop: false
      });
      expect(settledOrphanRows.filter((r) => r.dividerSubKind === 'compacting').length).assertEqual(0);
      expect(settledOrphanRows.filter((r) => r.dividerSubKind === 'compaction').length).assertEqual(0);
    });

    it('stageTurnModelWireSegmentsAndReactivity', 0, () => {
      // Exercises all 6 wire segment kinds (`step_group`, `assistant_message`, `agent_message`,
      // `notice`, `compaction`, `wakeup`), two independent 13-step groups, and in-place
      // `@Trace` reactivity when a tool transitions `running -> failed` under the same `itemKey`.
      const group0Items = makeToolItems(13, 10, 'completed');
      const group1ItemsRunning = makeToolItems(13, 30, 'running');
      const turnDto: StageTurnDto = {
        key: 'turn-prompt-1',
        turn_index: 0,
        anchor_seq: 0,
        user_prompt: {
          item_type: 'user_prompt',
          seq: 1,
          message_id: 'prompt-1',
          text: '/plan Ship PR-3',
          display_text: 'Ship PR-3',
          slash_directive: '/plan',
          badges: [
            { kind: 'slash', label: '/plan', path: null },
            { kind: 'file', label: 'stage.rs', path: 'crates/orbit-client-core/src/stage.rs' }
          ]
        },
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: 'Ran 26 steps',
        work_summary_live_label: 'Working…',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [
          {
            kind: 'step_group',
            key: 'steps-tool-10',
            first_seq: 10,
            items: group0Items,
            work_ordinal: 0,
            fold_hint: makeFoldHint(5, null, false),
            has_following_content: true,
            has_running_step: false
          },
          {
            kind: 'assistant_message',
            key: 'msg-mid',
            item: { item_type: 'assistant_message', seq: 25, item_id: 'mid', text: 'Halfway' }
          },
          {
            kind: 'agent_message',
            key: 'am-26',
            item: {
              item_type: 'agent_message',
              seq: 26,
              message_id: 'am-26',
              visibility: 'inline_card',
              clean_text: 'Worker failed',
              text: 'Agent w1 failed.\n<agent-response>Worker failed</agent-response>'
            }
          },
          {
            kind: 'notice',
            key: 'notice-27',
            item: { item_type: 'notice', seq: 27, level: 'warning', message: 'Check logs' }
          },
          { kind: 'compaction', key: 'compact-28', label: 'Context compacted' },
          { kind: 'wakeup', key: 'wakeup-29', label: 'Resumed from timer' },
          {
            kind: 'step_group',
            key: 'steps-tool-30',
            first_seq: 30,
            items: group1ItemsRunning,
            work_ordinal: 1,
            fold_hint: makeFoldHint(5, null, false),
            has_following_content: false,
            has_running_step: true
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: true,
        started_at_ms: 1000,
        completed_at_ms: null,
        fold_hint: makeFoldHint(5, null, false)
      };

      const model = new OrbitStageTurnModel(turnDto);
      expect(model.displaySegments.length).assertEqual(7);
      expect(model.displaySegments[0].kind).assertEqual('step_group');
      expect(model.displaySegments[1].kind).assertEqual('assistant_message');
      expect(model.displaySegments[2].kind).assertEqual('agent_message');
      expect(model.displaySegments[3].kind).assertEqual('notice');
      expect(model.displaySegments[4].kind).assertEqual('compaction');
      expect(model.displaySegments[5].kind).assertEqual('wakeup');
      expect(model.displaySegments[6].kind).assertEqual('step_group');
      expect(model.displaySegments[0].workOrdinal).assertEqual(0);
      expect(model.displaySegments[6].workOrdinal).assertEqual(1);

      // Reveal group 0 ONLY — group 1 stays collapsed
      model.displaySegments[0].earlierStepsRevealed = true;
      model.displaySegments[0].earlierStepsAnchorSeq = 0;
      expect(model.displaySegments[0].earlierStepsRevealed).assertTrue();
      expect(model.displaySegments[6].earlierStepsRevealed).assertFalse();

      // Capture exact reference to the last tool item in group 1 before transition
      const lastToolRef = model.displaySegments[6].items[12];
      expect(lastToolRef.itemKey).assertEqual('tool_call:call-42');
      expect(lastToolRef.isTrailingFailure).assertFalse();

      // Transition anchorSeq 0 -> 50 and last tool running -> failed under identical itemKey
      const updatedDto: StageTurnDto = {
        key: turnDto.key,
        turn_index: turnDto.turn_index,
        anchor_seq: 50,
        user_prompt: turnDto.user_prompt,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: turnDto.work_summary_label,
        work_summary_live_label: turnDto.work_summary_live_label,
        work_summary_includes_failure: true,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [
          turnDto.live_segments[0],
          turnDto.live_segments[1],
          turnDto.live_segments[2],
          turnDto.live_segments[3],
          turnDto.live_segments[4],
          turnDto.live_segments[5],
          {
            kind: 'step_group',
            key: 'steps-tool-30',
            first_seq: 30,
            items: makeToolItems(13, 30, 'failed'),
            work_ordinal: 1,
            fold_hint: makeFoldHint(5, 12, false),
            has_following_content: false,
            has_running_step: false
          }
        ],
        turn_diffs: [],
        has_error: true,
        has_unrecovered_error: true,
        has_active_item: false,
        started_at_ms: 1000,
        completed_at_ms: 45_000,
        fold_hint: makeFoldHint(5, 12, false)
      };

      model.patchFromDto(updatedDto);
      // Same object instance updated reactively in place!
      expect(model.displaySegments[6].items[12] === lastToolRef).assertTrue();
      expect(lastToolRef.status).assertEqual('failed');
      expect(lastToolRef.isTrailingFailure).assertTrue();
      // Optimistic anchor 0 -> 50 preserved group 0 reveal while group 1 stays collapsed
      expect(model.displaySegments[0].earlierStepsRevealed).assertTrue();
      expect(model.displaySegments[0].earlierStepsAnchorSeq).assertEqual(50);
      expect(model.displaySegments[6].earlierStepsRevealed).assertFalse();
    });

    it('promptBubbleRichBlockAndMathLightboxParity', 0, () => {
      // Slash, image, and non-image attachment badge separation (P1-18 + Desktop image thumbnail parity)
      const sep = separatePromptBadges('/plan', [
        { kind: 'slash', label: '/plan', path: null },
        { kind: 'image', label: 'image.png', path: '/Users/test/.orbit/attachments/image.png' },
        { kind: 'file', label: 'main.rs', path: 'src/main.rs' }
      ]);
      expect(sep.slashDirective).assertEqual('/plan');
      expect(sep.imageBadges.length).assertEqual(1);
      expect(sep.imageBadges[0].label).assertEqual('image.png');
      expect(sep.imageBadges[0].path).assertEqual('/Users/test/.orbit/attachments/image.png');
      expect(sep.attachmentBadges.length).assertEqual(1);
      expect(sep.attachmentBadges[0].label).assertEqual('main.rs');

      // Prompt image cache: local seeding, recent-sent lookup, invalidation, data URI resolution
      clearPromptImageCacheForTests();
      seedPromptImagePreview('h1', '/tmp/shot.png', 'file://local/shot.png', true);
      const seeded = getCachedPromptImage('h1', '/tmp/shot.png');
      expect(seeded !== null).assertTrue();
      expect(seeded!.status).assertEqual('ready');
      expect(seeded!.uri).assertEqual('file://local/shot.png');
      expect(seeded!.isLocalSeed).assertTrue();
      invalidatePromptImageCacheEntry('h1', '/tmp/shot.png');
      expect(getCachedPromptImage('h1', '/tmp/shot.png') === null).assertTrue();

      recordRecentSentTurnImages('h1', 'ag1', 'Inspect this screenshot', [
        { label: 'image.png', path: '/Users/test/.orbit/attachments/1.png', localUri: 'file://local/1.png' }
      ]);
      const foundRecent = lookupRecentSentTurnImage('h1', 'ag1', 'Inspect this screenshot', 0, 'image.png');
      expect(foundRecent !== null).assertTrue();
      expect(foundRecent!.path).assertEqual('/Users/test/.orbit/attachments/1.png');
      expect(foundRecent!.localUri).assertEqual('file://local/1.png');

      const fakeImageFile: WorkspaceFileViewDto = {
        host_id: 'h1',
        cwd: '/repo',
        path: '/Users/test/.orbit/attachments/img.png',
        resolved_path: '/Users/test/.orbit/attachments/img.png',
        content: 'iVBORw0KGgo=',
        content_kind: 'image',
        mime_type: 'image/png',
        language: 'binary',
        size_bytes: 8,
        truncated: false,
        highlighted_lines: [],
        markdown_blocks: []
      };
      expect(resolveWorkspaceImageDataUri(fakeImageFile)).assertEqual('data:image/png;base64,iVBORw0KGgo=');
      const truncatedFile: WorkspaceFileViewDto = {
        host_id: 'h1',
        cwd: '/repo',
        path: fakeImageFile.path,
        resolved_path: fakeImageFile.resolved_path,
        content: fakeImageFile.content,
        content_kind: 'image',
        mime_type: 'image/png',
        language: 'binary',
        size_bytes: 99999999,
        truncated: true,
        highlighted_lines: [],
        markdown_blocks: []
      };
      expect(resolveWorkspaceImageDataUri(truncatedFile)).assertEqual('');
      clearPromptImageCacheForTests();

      // Table contentSig distinguishes alignments and cell boundaries (P1-9)
      const tblA: RichBlockDto = {
        kind: 'table',
        alignments: ['left', 'right'],
        headers: ['H1', 'H2'],
        rows: [['a', 'bc']]
      };
      const tblB: RichBlockDto = {
        kind: 'table',
        alignments: ['right', 'left'],
        headers: ['H1', 'H2'],
        rows: [['a', 'bc']]
      };
      const tblC: RichBlockDto = {
        kind: 'table',
        alignments: ['left', 'right'],
        headers: ['H1', 'H2'],
        rows: [['ab', 'c']]
      };
      expect(computeRichBlockContentSig(tblA) !== computeRichBlockContentSig(tblB)).assertTrue();
      expect(computeRichBlockContentSig(tblA) !== computeRichBlockContentSig(tblC)).assertTrue();

      // renderedPlainText aligns exactly with rendered Span character stream (P1-10)
      const listBlk = new OrbitRichBlockModel('list_item#0', {
        kind: 'list_item',
        ordered: false,
        checked: null,
        spans: [
          { text: 'Use ', bold: false, italic: false, strikethrough: false, inline_code: false, link_url: null },
          { text: 'foo', bold: false, italic: false, strikethrough: false, inline_code: true, link_url: null },
          {
            text: '\\alpha^2',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null,
            math_unicode: 'α²',
            math_complex: false
          },
          {
            text: '\\begin{matrix}1\\end{matrix}',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null,
            math_complex: true
          }
        ]
      });
      // List markers are rendered in a separate hanging-indent column outside the quotable text span.
      const listCap = resolveInlineMathCapsulePiece();
      expect(listBlk.renderedPlainText).assertEqual(`Use  foo α²${listCap}`);

      // Math Lightbox emits `<pre class="tex">` once when mathMl is empty (P1-10)
      const emptyMlHtml = buildMathLightboxHtml('x^2 + y^2', '', true);
      const firstPre = emptyMlHtml.indexOf('<pre class="tex">');
      const lastPre = emptyMlHtml.lastIndexOf('<pre class="tex">');
      expect(firstPre >= 0).assertTrue();
      expect(firstPre).assertEqual(lastPre);
    });

    it('promptImageCacheDeduplicationAndErrorCaching', 0, async (): Promise<void> => {
      clearPromptImageCacheForTests();
      let readCalls = 0;
      let releaseFirst: ((value: WorkspaceFileViewDto | null) => void) | null = null;
      const pendingReader = (
        _hostId: string,
        _cwd: string,
        path: string
      ): Promise<WorkspaceFileViewDto | null> => {
        readCalls += 1;
        return new Promise<WorkspaceFileViewDto | null>((resolve) => {
          releaseFirst = resolve;
          if (path === '/missing.png') {
            resolve(null);
          }
        });
      };

      // Concurrent loads for same (hostId, path) coalesce to a single daemon read
      const p1 = loadPromptImage('h1', '/repo', '/Users/test/.orbit/attachments/a.png', pendingReader);
      const p2 = loadPromptImage('h1', '/repo', '/Users/test/.orbit/attachments/a.png', pendingReader);
      expect(readCalls).assertEqual(1);
      expect(releaseFirst !== null).assertTrue();
      if (releaseFirst !== null) {
        const resolveFn: (value: WorkspaceFileViewDto | null) => void = releaseFirst;
        const resolvedFile: WorkspaceFileViewDto = {
          host_id: 'h1',
          cwd: '/repo',
          path: '/Users/test/.orbit/attachments/a.png',
          resolved_path: '/Users/test/.orbit/attachments/a.png',
          content: 'iVBORw0KGgo=',
          content_kind: 'image',
          mime_type: 'image/png',
          language: 'binary',
          size_bytes: 8,
          truncated: false,
          highlighted_lines: [],
          markdown_blocks: []
        };
        resolveFn(resolvedFile);
      }
      const res1 = await p1;
      const res2 = await p2;
      expect(res1.status).assertEqual('ready');
      expect(res1.uri).assertEqual('data:image/png;base64,iVBORw0KGgo=');
      expect(res2.status).assertEqual('ready');
      expect(res2.uri).assertEqual(res1.uri);

      // Subsequent call hits LRU cache without invoking reader again
      const res3 = await loadPromptImage('h1', '/repo', '/Users/test/.orbit/attachments/a.png', pendingReader);
      expect(readCalls).assertEqual(1);
      expect(res3.status).assertEqual('ready');

      // Missing/unreadable file caches error and does not loop daemon calls until invalidated
      const err1 = await loadPromptImage('h1', '/repo', '/missing.png', pendingReader);
      expect(err1.status).assertEqual('error');
      expect(readCalls).assertEqual(2);
      const err2 = await loadPromptImage('h1', '/repo', '/missing.png', pendingReader);
      expect(err2.status).assertEqual('error');
      expect(readCalls).assertEqual(2);

      // Invalidation clears cached error and allows retry
      invalidatePromptImageCacheEntry('h1', '/missing.png');
      const err3 = await loadPromptImage('h1', '/repo', '/missing.png', pendingReader);
      expect(err3.status).assertEqual('error');
      expect(readCalls).assertEqual(3);

      // Empty host/path fails safely without calling reader
      const emptyRes = await loadPromptImage('', '/repo', '/missing.png', pendingReader);
      expect(emptyRes.status).assertEqual('error');
      expect(readCalls).assertEqual(3);

      clearPromptImageCacheForTests();
    });

    it('trailingFailureStart', 0, () => {
      const allFailed: StepItemSummaryInput[] = [
        { itemType: 'tool_call', status: 'failed' },
        { itemType: 'tool_call', status: 'denied' }
      ];
      expect(findTrailingUnrecoveredFailureStartFromSummaries(allFailed)).assertEqual(0);

      const allRecovered: StepItemSummaryInput[] = [
        { itemType: 'tool_call', status: 'failed' },
        { itemType: 'tool_call', status: 'completed' }
      ];
      expect(findTrailingUnrecoveredFailureStartFromSummaries(allRecovered)).assertEqual(null);

      const midRecovered: StepItemSummaryInput[] = [
        { itemType: 'tool_call', status: 'failed' },
        { itemType: 'tool_call', status: 'completed' },
        { itemType: 'tool_call', status: 'denied' },
        { itemType: 'tool_call', status: 'failed' },
        { itemType: 'assistant_thinking', status: '' }
      ];
      const trailingStart = findTrailingUnrecoveredFailureStartFromSummaries(midRecovered);
      expect(trailingStart).assertEqual(2);
      expect(shouldAutoExpandToolRow(0, 'tool_call', 'failed', trailingStart)).assertFalse();
      expect(shouldAutoExpandToolRow(2, 'tool_call', 'denied', trailingStart)).assertTrue();
      expect(shouldAutoExpandToolRow(3, 'tool_call', 'failed', trailingStart)).assertTrue();
      expect(shouldAutoExpandToolRow(4, 'assistant_thinking', '', trailingStart)).assertFalse();

      const noTools: StepItemSummaryInput[] = [
        { itemType: 'assistant_thinking', status: '' },
        { itemType: 'assistant_message', status: '' }
      ];
      expect(findTrailingUnrecoveredFailureStartFromSummaries(noTools)).assertEqual(null);
    });

    it('visibilityRules', 0, () => {
      expect(resolveAgentVisibility('hidden')).assertEqual('hidden');
      expect(isAgentMessageVisible('hidden')).assertFalse();
      expect(resolveAgentVisibility('direct_prompt_bubble')).assertEqual('direct_prompt_bubble');
      expect(isAgentMessageVisible('direct_prompt_bubble')).assertTrue();
      expect(resolveAgentVisibility('inline_card')).assertEqual('inline_card');
      expect(isAgentMessageVisible('inline_card')).assertTrue();
      expect(resolveAgentVisibility('')).assertEqual('inline_card');
      expect(isAgentMessageVisible('unknown')).assertTrue();
    });

    it('composerTriggerAt', 0, () => {
      // Single shared vector JSON consumed by BOTH desktop (`composer-polish.test.ts`) and HarmonyOS!
      const vectors: string[] = caretVectorsFixture.vectors;
      expect(vectors.length >= 15).assertTrue();

      for (let v = 0; v < vectors.length; v++) {
        const text = vectors[v];
        for (let pos = 0; pos <= text.length; pos++) {
          const prefix = text.slice(0, pos);
          const expected = /^\s*\/([^\s/]*)$/.test(prefix)
            ? 'slash'
            : /(?:^|\s)@([^\s@]*)$/.test(prefix)
              ? 'mention'
              : null;
          const actual = detectActiveTriggerKind(text, pos);
          expect(actual).assertEqual(expected);
        }
      }
    });

    it('goalShelfReconcileAndElapsed', 0, () => {
      // Live running goal ticks forward on top of `active_duration_secs` (P1-14)
      const runningGoal = makeGoal('g-tick', 'running', 1000, 10_000, null, 45);
      expect(resolveGoalElapsedSecs(runningGoal, 25_000)).assertEqual(60);
      const pausedGoal = makeGoal('g-paused', 'paused', 1000, 10_000, null, 45);
      expect(resolveGoalElapsedSecs(pausedGoal, 25_000)).assertEqual(45);

      // Prepending older history keeps tailTurnKey unchanged -> NEVER false newTurnStarted (P1-14)
      const prevTail: GoalTailTurnSnapshot = {
        scopeKey: 'h1::a1',
        tailTurnKey: 'turn-99',
        totalTurnCount: 100
      };
      expect(detectNewTurnAppendedForScope(prevTail, 'h1::a1', 'turn-99', 150)).assertFalse();
      expect(detectNewTurnAppendedForScope(prevTail, 'h1::a2', 'turn-100', 101)).assertFalse();
      expect(detectNewTurnAppendedForScope(prevTail, 'h1::a1', 'turn-100', 101)).assertTrue();

      const emptyDismissed: Set<string> = new Set<string>();
      let state = createInitialGoalShelfState();

      const stale = makeGoal('g-stale', 'succeeded', 1000, 2000, 2000);
      let res = reconcileGoalShelf(state, {
        goal: stale,
        nowMs: 100_000,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      expect(res.state.visibleGoal).assertEqual(null);

      const live = makeGoal('g-live', 'running', 10_000, 12_000, null);
      res = reconcileGoalShelf(state, {
        goal: live,
        nowMs: 12_500,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      state = res.state;
      expect(state.visibleGoal !== null).assertTrue();
      expect(state.visibleGoal?.goal_id).assertEqual('g-live');

      const liveDone = makeGoal('g-live', 'succeeded', 10_000, 15_000, 15_000);
      res = reconcileGoalShelf(state, {
        goal: liveDone,
        nowMs: 15_000,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      state = res.state;
      expect(state.visibleGoal !== null).assertTrue();
      expect(res.autoDismissGoalId).assertEqual(null);

      res = reconcileGoalShelf(state, {
        goal: liveDone,
        nowMs: 15_000 + GOAL_SUCCEEDED_AUTO_DISMISS_MS - 100,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      state = res.state;
      expect(state.visibleGoal !== null).assertTrue();

      const expandedState: GoalShelfState = {
        visibleGoal: state.visibleGoal,
        seenLiveActiveGoalId: state.seenLiveActiveGoalId,
        pendingSucceededSinceMs: state.pendingSucceededSinceMs,
        expanded: true
      };
      res = reconcileGoalShelf(expandedState, {
        goal: liveDone,
        nowMs: 15_000 + GOAL_SUCCEEDED_AUTO_DISMISS_MS + 500,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      expect(res.state.visibleGoal !== null).assertTrue();

      res = reconcileGoalShelf(state, {
        goal: liveDone,
        nowMs: 15_000 + GOAL_SUCCEEDED_AUTO_DISMISS_MS,
        dismissedGoalIds: emptyDismissed,
        newTurnStarted: false
      });
      expect(res.state.visibleGoal).assertEqual(null);
      expect(res.autoDismissGoalId).assertEqual('g-live');

      const dismissedList = addDismissedGoalId([], 'g-live');
      const dismissedSet: Set<string> = new Set<string>(dismissedList);
      const hiddenAgain = reconcileGoalShelf(createInitialGoalShelfState(), {
        goal: live,
        nowMs: 16_000,
        dismissedGoalIds: dismissedSet,
        newTurnStarted: false
      });
      expect(hiddenAgain.state.visibleGoal).assertEqual(null);

      const nextGoal = makeGoal('g-next', 'paused', 20_000, 21_000, null);
      const nextRes = reconcileGoalShelf(hiddenAgain.state, {
        goal: nextGoal,
        nowMs: 21_500,
        dismissedGoalIds: dismissedSet,
        newTurnStarted: false
      });
      expect(nextRes.state.visibleGoal?.goal_id).assertEqual('g-next');
    });

    it('resolvePromptDispatchModeAndOccupancy', 0, () => {
      // Legacy status_label fallback for non-timer background tasks (desktop `agent-status.ts` parity).
      // Timer-only waits (`Waiting for timer`) deliberately return `false` here so they stay calm.
      expect(isAgentBackgroundWaiting(undefined, 'Running (2 background tasks)')).assertTrue();
      expect(isAgentBackgroundWaiting(undefined, 'Waiting for subagent')).assertTrue();
      expect(isAgentBackgroundWaiting(undefined, 'Waiting for timer')).assertFalse();
      expect(isAgentBackgroundWaiting(false, 'Running (2 background tasks)')).assertFalse();

      expect(resolvePromptDispatchMode({
        hasActiveAgent: true,
        isRunning: true,
        statusState: 'running',
        statusLabel: 'Running (1 background task)',
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false,
        supportsServerQueue: true,
        wantsSteer: true
      })).assertEqual('send_idle');

      expect(resolvePromptDispatchMode({
        hasActiveAgent: true,
        isRunning: true,
        statusState: 'awaiting_permission',
        isAwaitingPermission: true,
        hasPendingPermissions: true,
        hasPendingQuestions: false,
        hasBackgroundTasks: false,
        supportsServerQueue: true,
        wantsSteer: true
      })).assertEqual('enqueue_server');

      expect(resolvePromptDispatchMode({
        hasActiveAgent: true,
        isRunning: true,
        statusState: 'running',
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false,
        hasBackgroundTasks: false,
        supportsServerQueue: true,
        wantsSteer: true,
        isVoice: true
      })).assertEqual('enqueue_server');

      // Context occupancy strictly checks raw float thresholds (P1-7)
      expect(resolveContextOccupancyLevel(69.9)).assertEqual('normal');
      expect(resolveContextOccupancyLevel(70.0)).assertEqual('warning');
      expect(resolveContextOccupancyLevel(89.5)).assertEqual('warning');
      expect(resolveContextOccupancyLevel(90.0)).assertEqual('critical');
      expect(resolveContextOccupancyLevel(100.0)).assertEqual('critical');
    });

    it('decisionQuestionFormSemantics', 0, () => {
      const qs: QuestionItemDto[] = [
        { id: 'q1', header: null, question: 'Pick one', options: ['A', 'B'], is_multi_select: false },
        { id: 'q2', header: null, question: 'Pick many', options: ['X', 'Y'], is_multi_select: true }
      ];
      const scope = 'h1::a1';
      let sel: string[] = [];
      const custom: Map<string, string> = new Map<string, string>();
      expect(areAllQuestionsAnswered(scope, 'req1', qs, sel, custom)).assertFalse();

      // Single-select inside multi-question form enforces radio replacement
      sel = updateQuestionOptionSelection(sel, scope, 'req1', 'q1', 'A', false);
      sel = updateQuestionOptionSelection(sel, scope, 'req1', 'q1', 'B', false);
      expect(sel.length).assertEqual(1);
      expect(sel[0]).assertEqual('h1::a1::req1::q1::B');
      expect(areAllQuestionsAnswered(scope, 'req1', qs, sel, custom)).assertFalse();

      // Multi-select toggles independently
      sel = updateQuestionOptionSelection(sel, scope, 'req1', 'q2', 'X', true);
      sel = updateQuestionOptionSelection(sel, scope, 'req1', 'q2', 'Y', true);
      expect(sel.length).assertEqual(3);
      expect(areAllQuestionsAnswered(scope, 'req1', qs, sel, custom)).assertTrue();
    });

    it('diagramCacheLruAndDiskReconcile', 0, () => {
      expect(computeSha1Hex('')).assertEqual('da39a3ee5e6b4b0d3255bfef95601890afd80709');
      expect(computeSha1Hex('abc')).assertEqual('a9993e364706816aba3e25717850c26c9cd0d89d');

      const lru = new DiagramCacheLru(DIAGRAM_SVG_CACHE_MAX_ENTRIES);
      for (let i = 0; i < DIAGRAM_SVG_CACHE_MAX_ENTRIES; i++) {
        expect(lru.put(`k${i}`, `/cache/diagrams/k${i}.svg`).length).assertEqual(0);
      }
      expect(lru.size()).assertEqual(DIAGRAM_SVG_CACHE_MAX_ENTRIES);
      expect(lru.get('k0')).assertEqual('/cache/diagrams/k0.svg');
      const evictedOn49 = lru.put('k48', '/cache/diagrams/k48.svg');
      expect(evictedOn49.length).assertEqual(1);
      expect(evictedOn49[0].key).assertEqual('k1');

      // Persistent disk reconciliation across cold restarts (P1-12)
      const diskFiles: string[] = ['index.json', 'stale.svg.tmp.1'];
      for (let i = 0; i < 60; i++) {
        diskFiles.push(`svg_${i.toString().padStart(2, '0')}.svg`);
      }
      const plan48 = reconcileDiskSvgFiles(['svg_58', 'svg_59'], diskFiles, 48);
      expect(plan48.keptKeysOldestFirst.length).assertEqual(48);
      expect(plan48.keptKeysOldestFirst[47]).assertEqual('svg_59');
      expect(plan48.evictFilenames.indexOf('stale.svg.tmp.1') >= 0).assertTrue();
      expect(plan48.evictFilenames.length).assertEqual(13);

      const plan8 = reconcileDiskSvgFiles(plan48.keptKeysOldestFirst, diskFiles, 8);
      expect(plan8.keptKeysOldestFirst.length).assertEqual(8);

      // In-flight `.tmp` files must NOT be evicted during memory pressure (P1-12)
      const inFlight: Set<string> = new Set<string>(['active.svg.tmp.9']);
      const diskWithInFlight: string[] = [
        'index.json',
        'stale.svg.tmp.1',
        'active.svg.tmp.9',
        'svg_00.svg',
        'svg_01.svg'
      ];
      const planInFlight = reconcileDiskSvgFiles(['svg_00', 'svg_01'], diskWithInFlight, 8, inFlight);
      expect(planInFlight.evictFilenames.indexOf('stale.svg.tmp.1') >= 0).assertTrue();
      expect(planInFlight.evictFilenames.indexOf('active.svg.tmp.9')).assertEqual(-1);
    });

    it('round2ParityRegressions', 0, () => {
      // P1-2: Legacy AgentMessage fields stay intact while display_source_* powers navigation/UI
      const agentItem = new OrbitTimelineItemModel({
        item_type: 'agent_message',
        seq: 11,
        message_id: 'am-env',
        kind: 'direct_message',
        source_agent_id: null,
        source_host_id: null,
        source_title: null,
        event: null,
        display_source_agent_id: 'child',
        display_source_host_id: 'A',
        display_source_title: 'Worker',
        display_event: 'sent',
        text: '<orbit-system version="1" kind="agent-message">Hello</orbit-system>',
        clean_text: 'Hello',
        visibility: 'direct_prompt_bubble'
      });
      expect(agentItem.sourceAgentId).assertEqual('');
      expect(agentItem.displaySourceAgentId).assertEqual('child');
      expect(agentItem.displaySourceHostId).assertEqual('A');
      expect(agentItem.displaySourceTitle).assertEqual('Worker');
      expect(agentItem.displayEvent).assertEqual('sent');

      // P1-6: Voice dispatch on active agent routes through queue in running/awaiting/idle states,
      // while new session draft still uses send_idle.
      expect(resolvePromptDispatchMode({
        hasActiveAgent: true,
        isRunning: false,
        statusState: 'idle',
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false,
        supportsServerQueue: true,
        wantsSteer: false,
        isVoice: true
      })).assertEqual('enqueue_server');
      expect(resolvePromptDispatchMode({
        hasActiveAgent: true,
        isRunning: false,
        statusState: 'idle',
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false,
        supportsServerQueue: false,
        wantsSteer: false,
        isVoice: true
      })).assertEqual('enqueue_local');
      expect(resolvePromptDispatchMode({
        hasActiveAgent: false,
        isRunning: false,
        statusState: 'idle',
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false,
        supportsServerQueue: true,
        wantsSteer: false,
        isVoice: true
      })).assertEqual('send_idle');

      // Single stationary right-action slot parity with Desktop:
      // voice_stop > busy(canSend ? send_busy : stop) > idle(canSend ? send_idle : voice_idle)
      expect(resolveHarmonyComposerRightAction(true, true, true)).assertEqual('voice_stop');
      expect(resolveHarmonyComposerRightAction(true, false, false)).assertEqual('voice_stop');
      expect(resolveHarmonyComposerRightAction(false, true, false)).assertEqual('stop');
      expect(resolveHarmonyComposerRightAction(false, true, true)).assertEqual('send_busy');
      expect(resolveHarmonyComposerRightAction(false, false, true)).assertEqual('send_idle');
      expect(resolveHarmonyComposerRightAction(false, false, false)).assertEqual('voice_idle');
      expect(shouldSubmitOnComposerEnterKey(EnterKeyType.Send)).assertTrue();
      expect(shouldSubmitOnComposerEnterKey(EnterKeyType.Done)).assertTrue();
      expect(shouldSubmitOnComposerEnterKey(EnterKeyType.NEW_LINE)).assertFalse();

      // P1-9: Same-index table cell mutation updates OrbitTableRowModel cells and bumps version
      const tblBlock = new OrbitRichBlockModel('table#0', {
        kind: 'table',
        headers: ['Metric', 'Value'],
        rows: [['Latency', '12ms']],
        alignments: ['left', 'right']
      });
      expect(tblBlock.tableRowModels.length).assertEqual(1);
      const v0 = tblBlock.tableRowModels[0].version;
      const cv0 = tblBlock.tableContentVersion;
      tblBlock.patchFromDto({
        kind: 'table',
        headers: ['Metric', 'Value'],
        rows: [['Latency', '8ms']],
        alignments: ['left', 'right']
      });
      expect(tblBlock.tableRowModels[0].cells[1]).assertEqual('8ms');
      expect(tblBlock.tableRowModels[0].version > v0).assertTrue();
      expect(tblBlock.tableContentVersion > cv0).assertTrue();

      // P1-10: Quoting a complex math capsule (`' 公式 '`) resolves back to original LaTeX TeX
      const mathPara = new OrbitRichBlockModel('paragraph#0', {
        kind: 'paragraph',
        spans: [
          { text: 'Matrix ', bold: false, italic: false, strikethrough: false, inline_code: false, link_url: null },
          {
            text: '\\begin{matrix}1&0\\\\0&1\\end{matrix}',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null,
            math_complex: true,
            math_ml: '<math><mtable></mtable></math>'
          },
          { text: ' holds.', bold: false, italic: false, strikethrough: false, inline_code: false, link_url: null }
        ]
      });
      const mathCap = resolveInlineMathCapsulePiece();
      expect(mathPara.renderedPlainText).assertEqual(`Matrix ${mathCap} holds.`);
      expect(mathPara.renderedQuoteMappings.length).assertEqual(1);
      const quotedAll = extractQuotedSourceText(
        mathPara.renderedPlainText,
        mathPara.renderedQuoteMappings,
        0,
        mathPara.renderedPlainText.length
      );
      expect(quotedAll).assertEqual('Matrix $\\begin{matrix}1&0\\\\0&1\\end{matrix}$ holds.');
      const capsuleStart = mathPara.renderedPlainText.indexOf(mathCap);
      const quotedOnlyFormula = extractQuotedSourceText(
        mathPara.renderedPlainText,
        mathPara.renderedQuoteMappings,
        capsuleStart,
        capsuleStart + mathCap.length
      );
      expect(quotedOnlyFormula).assertEqual('$\\begin{matrix}1&0\\\\0&1\\end{matrix}$');

      // P1-11: Without `display_segments`, displaySegments reuses exact liveSegments instances
      const liveOnlyTurn: StageTurnDto = {
        key: 'turn-reuse',
        turn_index: 0,
        anchor_seq: 1,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        compactions: [],
        live_segments: [
          {
            kind: 'assistant_message',
            key: 'seg-a1',
            item: { item_type: 'assistant_message', seq: 2, item_id: 'a1', text: 'Streaming…', streaming: true }
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: true,
        started_at_ms: 1000,
        completed_at_ms: null
      };
      const turnModel = new OrbitStageTurnModel(liveOnlyTurn);
      expect(turnModel.displaySegments.length).assertEqual(1);
      expect(turnModel.displaySegments[0] === turnModel.liveSegments[0]).assertTrue();

      // P1-18: Leading duplicated slash directive stripped cleanly in prompt bubble logic
      expect(stripDuplicatedLeadingDirective('/plan Show the result.', '/plan')).assertEqual('Show the result.');
      expect(stripDuplicatedLeadingDirective('/PLAN   Check diff', '/plan')).assertEqual('Check diff');
      expect(stripDuplicatedLeadingDirective('Show the result.', '/plan')).assertEqual('Show the result.');
      expect(stripDuplicatedLeadingDirective('/plan', '/plan')).assertEqual('');

      // N4: Caret reconciliation handles BOTH selection-before-change and change-before-selection
      let caret = createInitialComposerCaretState();
      // Start with "abcd" (len 4), caret at 2
      caret = reconcileComposerCaretOnSelection(caret, 2, 2, 4);
      expect(caret.caretOffset).assertEqual(2);
      // Selection-first mid-insert: platform reports (3, 3) BEFORE onChange("abXcd") (len 5)
      caret = reconcileComposerCaretOnSelection(caret, 3, 3, 4);
      caret = reconcileComposerCaretOnChange(caret, 4, 5);
      expect(caret.caretOffset).assertEqual(3);

      // Selection-first append at end: "abXcd" (len 5), caret at 5 -> selection (6, 6) BEFORE onChange (len 6)
      caret = reconcileComposerCaretOnSelection(caret, 5, 5, 5);
      caret = reconcileComposerCaretOnSelection(caret, 6, 6, 5);
      caret = reconcileComposerCaretOnChange(caret, 5, 6);
      expect(caret.caretOffset).assertEqual(6);

      // Change-first after cursor tap: tap to 2 (from 6), then onChange inserts 1 char (6 -> 7)
      caret = reconcileComposerCaretOnSelection(caret, 2, 2, 6);
      caret = reconcileComposerCaretOnChange(caret, 6, 7);
      expect(caret.caretOffset).assertEqual(3);
    });

    it('round3ParityRegressions', 0, async () => {
      // R3-05: Bidirectional Goal list-read vs edit race protection
      const hostId = 'h1';
      const oldGoal = makeGoal('g1', 'running', 1000, 1000, null);
      oldGoal.objective = 'old';
      const editedGoal = makeGoal('g1', 'running', 1000, 2000, null);
      editedGoal.objective = 'edited';

      // Case 1: list started at v0, edit completed first (v1 -> edited), stale list returns old -> keep edited
      const curVers1: Map<string, number> = new Map<string, number>();
      curVers1.set('h1::g1', 1);
      const curCommit1: Map<string, number> = new Map<string, number>();
      curCommit1.set('h1::g1', 1);
      const readStart1: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([['h1::g1', 0]]),
        committedVersions: new Map<string, number>([['h1::g1', 0]])
      };
      const inFlight1: Map<string, number> = new Map<string, number>();
      const merged1 = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [editedGoal],
        [oldGoal],
        curVers1,
        curCommit1,
        readStart1,
        inFlight1
      );
      expect(merged1.length).assertEqual(1);
      expect(merged1[0].objective).assertEqual('edited');
      expect(curVers1.get('h1::g1')).assertEqual(1);

      // Case 2: list started at v0, edit is in-flight (v1, inFlight=1), list returns first ->
      // local kept and curVers2 NOT bumped so edit still matches v1 when it returns!
      const curVers2: Map<string, number> = new Map<string, number>();
      curVers2.set('h1::g1', 1);
      const curCommit2: Map<string, number> = new Map<string, number>();
      const readStart2: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([['h1::g1', 0]]),
        committedVersions: new Map<string, number>([['h1::g1', 0]])
      };
      const inFlight2: Map<string, number> = new Map<string, number>();
      inFlight2.set('h1::g1', 1);
      const merged2 = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [oldGoal],
        [oldGoal],
        curVers2,
        curCommit2,
        readStart2,
        inFlight2
      );
      expect(merged2.length).assertEqual(1);
      expect(curVers2.get('h1::g1')).assertEqual(1);

      // R3-06: Failed queue reorder rollback preserves concurrently added item C
      const rolledBack = rollbackQueueOrderPreservingNewItems(
        ['B', 'A', 'C'],
        ['A', 'B'],
        (x: string): string => x
      );
      expect(rolledBack.length).assertEqual(3);
      expect(rolledBack[0]).assertEqual('A');
      expect(rolledBack[1]).assertEqual('B');
      expect(rolledBack[2]).assertEqual('C');

      // R3-08: Preserve `stepsExpanded` & `earlierStepsRevealed` across first `live_segments -> display_segments` transition
      const stepTool: TimelineItemDto = {
        item_type: 'tool_call',
        seq: 2,
        call_id: 'tool-read-1',
        status: 'completed',
        detail: { kind: 'file_read', path: 'src/lib.rs' }
      };
      const baseTurn: StageTurnDto = {
        key: 'turn-r3-08',
        turn_index: 0,
        anchor_seq: 1,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: '',
        work_summary_live_label: 'Working',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        compactions: [],
        live_segments: [
          {
            kind: 'step_group',
            key: 'steps-tool-read-1',
            items: [stepTool],
            has_running_step: true,
            has_following_content: false
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: true,
        started_at_ms: 1000,
        completed_at_ms: null
      };
      const r3TurnModel = new OrbitStageTurnModel(baseTurn);
      expect(r3TurnModel.displaySegments.length).assertEqual(1);
      r3TurnModel.displaySegments[0].stepsExpanded = true;
      r3TurnModel.displaySegments[0].earlierStepsRevealed = true;
      r3TurnModel.displaySegments[0].earlierStepsAnchorSeq = 1;

      const withHiddenNotif: StageTurnDto = {
        key: 'turn-r3-08',
        turn_index: 0,
        anchor_seq: 1,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: emptyWorkCounts(),
        work_summary_label: '',
        work_summary_live_label: 'Working',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        compactions: [],
        live_segments: [
          {
            kind: 'step_group',
            key: 'steps-tool-read-1',
            items: [stepTool],
            has_running_step: true,
            has_following_content: false
          }
        ],
        display_segments: [
          {
            kind: 'step_group',
            key: 'steps-tool-read-1',
            items: [stepTool],
            has_running_step: true,
            has_following_content: false
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: true,
        started_at_ms: 1000,
        completed_at_ms: null
      };
      r3TurnModel.patchFromDto(withHiddenNotif);
      expect(r3TurnModel.displaySegments.length).assertEqual(1);
      expect(r3TurnModel.displaySegments[0].segKey).assertEqual('steps-tool-read-1');
      expect(r3TurnModel.displaySegments[0].stepsExpanded).assertTrue();
      expect(r3TurnModel.displaySegments[0].earlierStepsRevealed).assertTrue();

      // Reverse transition back to `display_segments: undefined` also retains user fold flags
      r3TurnModel.patchFromDto(baseTurn);
      expect(r3TurnModel.displaySegments[0].stepsExpanded).assertTrue();
      expect(r3TurnModel.displaySegments[0].earlierStepsRevealed).assertTrue();

      // R3-10 / Nit 1: Real production QuestionDraftCoordinator preserves drafts on failure/rejection and clears only on confirm
      const coord = new QuestionDraftCoordinator();
      const qSingle: QuestionItemDto = {
        id: 'q1',
        header: 'Confirm',
        question: 'Confirm?',
        options: ['Yes', 'No'],
        is_multi_select: false
      };
      const d1 = coord.getOrCreateCustomDraft('h1::a1', 'req1', 'q1');
      d1.text = 'My custom retry text';
      coord.selectOption('h1::a1', 'req1', qSingle, 'Yes');
      coord.selectOption('h1::a1', 'req2', qSingle, 'Yes');

      const failedOutcome = await coord.submitAnswer(
        'h1::a1',
        'req1',
        [['Yes']],
        async (): Promise<boolean> => false
      );
      expect(failedOutcome).assertFalse();
      expect(coord.getOrCreateCustomDraft('h1::a1', 'req1', 'q1').text).assertEqual('My custom retry text');
      expect(coord.selectedOptions.length).assertEqual(2);

      const rejectedOutcome = await coord.submitAnswer(
        'h1::a1',
        'req1',
        [['My custom retry text']],
        async (): Promise<boolean> => {
          throw new Error('daemon rejected');
        }
      );
      expect(rejectedOutcome).assertFalse();
      expect(coord.getOrCreateCustomDraft('h1::a1', 'req1', 'q1').text).assertEqual('My custom retry text');
      expect(coord.selectedOptions.length).assertEqual(2);

      const okOutcome = await coord.submitAnswer(
        'h1::a1',
        'req1',
        [['My custom retry text']],
        async (): Promise<boolean> => true
      );
      expect(okOutcome).assertTrue();
      expect(coord.getOrCreateCustomDraft('h1::a1', 'req1', 'q1').text).assertEqual('');
      expect(coord.selectedOptions.length).assertEqual(1);
      expect(coord.isOptionSelected('h1::a1', 'req2', 'q1', 'Yes')).assertTrue();

      // N4: Duplicate identical selection offset notifications before onChange must not double-shift
      let dupCaret = createInitialComposerCaretState();
      dupCaret = reconcileComposerCaretOnSelection(dupCaret, 2, 2, 4);
      dupCaret = reconcileComposerCaretOnSelection(dupCaret, 3, 3, 4);
      dupCaret = reconcileComposerCaretOnSelection(dupCaret, 3, 3, 4);
      dupCaret = reconcileComposerCaretOnChange(dupCaret, 4, 5);
      expect(dupCaret.caretOffset).assertEqual(3);
    });

    it('round4ParityRegressions', 0, async () => {
      // R4-05: Edit-first, list-read-second must NOT overwrite confirmed edited Goal
      const hostId = 'h1';
      const oldGoal = makeGoal('g1', 'running', 1000, 1000, null);
      oldGoal.objective = 'old';
      const editedGoal = makeGoal('g1', 'running', 1000, 2000, null);
      editedGoal.objective = 'edited';
      const writeVers: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const readStartWhileEditInFlight: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([['h1::g1', 1]]),
        committedVersions: new Map<string, number>([['h1::g1', 0]])
      };
      // Edit confirms first: committedVersion advances 0 -> 1, inFlight drops to 0.
      const committedAfterEdit: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const emptyInFlight: Map<string, number> = new Map<string, number>();
      const preservedEdit = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [editedGoal],
        [oldGoal],
        writeVers,
        committedAfterEdit,
        readStartWhileEditInFlight,
        emptyInFlight
      );
      expect(preservedEdit.length).assertEqual(1);
      expect(preservedEdit[0].objective).assertEqual('edited');

      // Conversely, if the edit FAILED (committedVersion stayed 0, inFlight=0), fresh list read is accepted.
      const uncommittedAfterFail: Map<string, number> = new Map<string, number>([['h1::g1', 0]]);
      const serverTruth = makeGoal('g1', 'running', 1000, 3000, null);
      serverTruth.objective = 'server_latest';
      const acceptedAfterFail = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [oldGoal],
        [serverTruth],
        writeVers,
        uncommittedAfterFail,
        readStartWhileEditInFlight,
        emptyInFlight
      );
      expect(acceptedAfterFail.length).assertEqual(1);
      expect(acceptedAfterFail[0].objective).assertEqual('server_latest');

      // R4-06 / R7-04: Failed-retryable and pending-confirm queue items are NEVER deleted on empty
      // server snapshots, and settle to `consumed_cleanup` when authoritative timeline confirms the
      // stable message ID (`seq > 0`) with no active in-flight op!
      expect(reconcileServerQueueMirrorItem(false, false, 'failed_retryable', false)).assertEqual('keep_unchanged');
      expect(reconcileServerQueueMirrorItem(false, false, 'failed_retryable', true)).assertEqual('consumed_cleanup');
      expect(reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false)).assertEqual('keep_unchanged');
      expect(reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', true)).assertEqual('consumed_cleanup');
      expect(reconcileServerQueueMirrorItem(true, false, 'pending_server_confirm', false)).assertEqual('keep_confirmed');
      expect(reconcileServerQueueMirrorItem(false, false, 'confirmed_queued', false)).assertEqual('consumed_cleanup');
      expect(reconcileServerQueueMirrorItem(false, true, 'confirmed_queued', false)).assertEqual('keep_unchanged');
      expect(shouldShowLocalQueueMirrorItem(false, false, 'failed_retryable')).assertTrue();
      expect(shouldShowLocalQueueMirrorItem(false, false, 'pending_server_confirm')).assertTrue();
      expect(shouldShowLocalQueueMirrorItem(false, false, 'confirmed_queued')).assertFalse();

      // R4-07 / R4-09: Composer text handoff (append on edit, prepend on failed idle send)
      expect(mergeComposerTextParts('newly typed', 'failed original', true)).assertEqual('failed original\nnewly typed');
      expect(mergeComposerTextParts('', 'failed original', true)).assertEqual('failed original');
      expect(mergeComposerTextParts('existing draft', 'edited queued', false)).assertEqual('existing draft\nedited queued');

      // R4-10 / Nit 1: Real production QuestionDraftCoordinator preserves scope A drafts across A -> B -> A switch
      const crossCoord = new QuestionDraftCoordinator();
      const qMulti: QuestionItemDto = {
        id: 'q1',
        header: 'Options',
        question: 'Pick options',
        options: ['Alpha', 'Beta'],
        is_multi_select: true
      };
      const scopeA = QuestionDraftCoordinator.scopePrefix('h1', 'agentA');
      const scopeB = QuestionDraftCoordinator.scopePrefix('h1', 'agentB');
      crossCoord.getOrCreateCustomDraft(scopeA, 'reqA', 'q1').text = 'Draft answer for A';
      crossCoord.selectOption(scopeA, 'reqA', qMulti, 'Alpha');

      let resolveSubmitA: (ok: boolean) => void = (_v: boolean): void => {};
      const inFlightPromise = crossCoord.submitAnswer(
        scopeA,
        'reqA',
        [['Alpha', 'Draft answer for A']],
        (): Promise<boolean> => new Promise<boolean>((resolve: (v: boolean) => void): void => {
          resolveSubmitA = resolve;
        })
      );
      // Duplicate tap while in-flight is rejected without invoking a second RPC
      const dupTap = await crossCoord.submitAnswer(
        scopeA,
        'reqA',
        [['Alpha', 'Draft answer for A']],
        async (): Promise<boolean> => true
      );
      expect(dupTap).assertFalse();
      expect(crossCoord.isSubmitting(scopeA, 'reqA')).assertTrue();

      // Switch to B and prune B's empty pending set -> MUST NOT touch A's drafts or selections!
      crossCoord.pruneResolvedInScope(scopeB, new Set<string>());
      // Deliver rejection for A while viewing B
      resolveSubmitA(false);
      const settledA = await inFlightPromise;
      expect(settledA).assertFalse();

      // Switch back to A where reqA is still pending -> draft text and Alpha selection survive!
      crossCoord.pruneResolvedInScope(scopeA, new Set<string>(['reqA']));
      expect(crossCoord.getOrCreateCustomDraft(scopeA, 'reqA', 'q1').text).assertEqual('Draft answer for A');
      expect(crossCoord.isOptionSelected(scopeA, 'reqA', 'q1', 'Alpha')).assertTrue();

      // Retry succeeds -> clears reqA cleanly
      const retryOk = await crossCoord.submitAnswer(
        scopeA,
        'reqA',
        [['Alpha', 'Draft answer for A']],
        async (): Promise<boolean> => true
      );
      expect(retryOk).assertTrue();
      expect(crossCoord.getOrCreateCustomDraft(scopeA, 'reqA', 'q1').text).assertEqual('');
      expect(crossCoord.isOptionSelected(scopeA, 'reqA', 'q1', 'Alpha')).assertFalse();
    });

    it('round5ParityRegressions', 0, () => {
      // R5-04: Both Goal edit-failure orderings MUST preserve & surface `server latest`
      const hostId = 'h1';
      const origGoal = makeGoal('g1', 'running', 1000, 1000, null);
      origGoal.objective = 'original';
      const serverLatest = makeGoal('g1', 'running', 1000, 2000, null);
      serverLatest.objective = 'server latest';

      // Order A: Edit in-flight (writeVer=1, inFlight=1) -> list returns `server latest` (stashed)
      // -> edit fails (inFlight=0, committed=0) -> replay stashed `server latest` immediately!
      const writeVersA: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const committedA: Map<string, number> = new Map<string, number>([['h1::g1', 0]]);
      const inFlightA: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const stashedA: Map<string, PendingServerGoalCandidate> =
        new Map<string, PendingServerGoalCandidate>();
      const readStartA: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([['h1::g1', 1]]),
        committedVersions: new Map<string, number>([['h1::g1', 0]])
      };
      const whileInFlight = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [serverLatest],
        writeVersA,
        committedA,
        readStartA,
        inFlightA,
        stashedA
      );
      expect(whileInFlight[0].objective).assertEqual('original');
      expect(stashedA.has('h1::g1')).assertTrue();
      inFlightA.delete('h1::g1');
      const afterFailA = applyPendingServerGoalOnWriteFailure(
        hostId,
        'g1',
        whileInFlight,
        committedA,
        inFlightA,
        stashedA
      );
      expect(afterFailA[0].objective).assertEqual('server latest');
      expect(stashedA.has('h1::g1')).assertFalse();

      // Order B: List starts at writeVer=0/committed=0 -> edit starts (writeVer=1) and FAILS
      // (committed still 0, inFlight=0) -> list returns `server latest` -> accepted immediately!
      const readStartB: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([['h1::g1', 0]]),
        committedVersions: new Map<string, number>([['h1::g1', 0]])
      };
      const writeVersB: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const committedB: Map<string, number> = new Map<string, number>([['h1::g1', 0]]);
      const inFlightB: Map<string, number> = new Map<string, number>();
      const afterFailB = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [serverLatest],
        writeVersB,
        committedB,
        readStartB,
        inFlightB
      );
      expect(afterFailB[0].objective).assertEqual('server latest');

      // R5-05: Client-local optimistic projection NEVER promotes to `confirmed_queued`;
      // explicit server rejection transitions to `mark_failed_retryable` preserving item & PNG!
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false, true, false)
      ).assertEqual('keep_unchanged');
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false, false, true)
      ).assertEqual('mark_failed_retryable');
      expect(
        reconcileServerQueueMirrorItem(true, false, 'pending_server_confirm', false, false, false)
      ).assertEqual('keep_confirmed');
      // R5-06: Idle direct dispatch confirmed by authoritative `u_q_<queue_id>` timeline cleans up
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', true, false, false)
      ).assertEqual('consumed_cleanup');

      // R5-08: Cross-device collision-free queue IDs even at identical timestamp + seq
      const nonceA = generateRandomHexNonce(8);
      const nonceB = generateRandomHexNonce(8);
      const qA = buildCrossDeviceUniqueQueueId(1234567890123, nonceA, 1);
      const qB = buildCrossDeviceUniqueQueueId(1234567890123, nonceB, 1);
      expect(qA === qB).assertFalse();
      expect(qA.startsWith('q_1234567890123_')).assertTrue();
      expect(qB.startsWith('q_1234567890123_')).assertTrue();
      const qA2 = buildCrossDeviceUniqueQueueId(1234567890123, nonceA, 1);
      expect(qA === qA2).assertFalse();
    });

    it('round6ParityRegressions', 0, () => {
      const hostId = 'h1';
      const origGoal = makeGoal('g1', 'running', 1000, 1000, null);
      origGoal.objective = 'original';
      const oldServerGoal = makeGoal('g1', 'running', 1000, 1500, null);
      oldServerGoal.objective = 'old server snapshot';

      // R6-05 Case 1: Edit in-flight -> receive `[oldServerGoal]` (readSeq=1), then receive `[]`
      // (readSeq=2), then edit fails -> absence overrides older present candidate and removes `g1`!
      const writeVers1: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const committed1: Map<string, number> = new Map<string, number>([['h1::g1', 0]]);
      const inFlight1: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const stashed1: Map<string, PendingServerGoalCandidate> =
        new Map<string, PendingServerGoalCandidate>();
      const afterOldList = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [oldServerGoal],
        writeVers1,
        committed1,
        {
          writeVersions: new Map<string, number>([['h1::g1', 1]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 1
        },
        inFlight1,
        stashed1
      );
      expect(afterOldList.length).assertEqual(1);
      expect(stashed1.get('h1::g1')?.present).assertTrue();
      const afterEmptyList = mergeGoalRunsPreservingNewerWrites(
        hostId,
        afterOldList,
        [],
        writeVers1,
        committed1,
        {
          writeVersions: new Map<string, number>([['h1::g1', 1]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 2
        },
        inFlight1,
        stashed1
      );
      expect(afterEmptyList.length).assertEqual(1);
      expect(stashed1.get('h1::g1')?.present).assertFalse();
      inFlight1.delete('h1::g1');
      const final1 = applyPendingServerGoalOnWriteFailure(
        hostId,
        'g1',
        afterEmptyList,
        committed1,
        inFlight1,
        stashed1
      );
      expect(final1.length).assertEqual(0);
      expect(stashed1.has('h1::g1')).assertFalse();

      // R6-05 Case 2: Edit in-flight -> ONLY receive `[]` -> edit fails -> `original` removed!
      const writeVers2: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const committed2: Map<string, number> = new Map<string, number>([['h1::g1', 0]]);
      const inFlight2: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const stashed2: Map<string, PendingServerGoalCandidate> =
        new Map<string, PendingServerGoalCandidate>();
      const afterOnlyEmpty = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [],
        writeVers2,
        committed2,
        {
          writeVersions: new Map<string, number>([['h1::g1', 1]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 10
        },
        inFlight2,
        stashed2
      );
      expect(afterOnlyEmpty.length).assertEqual(1);
      expect(stashed2.get('h1::g1')?.present).assertFalse();
      inFlight2.delete('h1::g1');
      const final2 = applyPendingServerGoalOnWriteFailure(
        hostId,
        'g1',
        afterOnlyEmpty,
        committed2,
        inFlight2,
        stashed2
      );
      expect(final2.length).assertEqual(0);

      // R6-05 Case 3: Out-of-order list delivery (newer `[]` readSeq=20 arrives BEFORE stale
      // `[oldServerGoal]` readSeq=19) -> edit fails -> stale list must NOT resurrect `g1`!
      const inFlight3: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const stashed3: Map<string, PendingServerGoalCandidate> =
        new Map<string, PendingServerGoalCandidate>();
      const step3a = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [],
        writeVers2,
        committed2,
        {
          writeVersions: new Map<string, number>([['h1::g1', 1]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 20
        },
        inFlight3,
        stashed3
      );
      const step3b = mergeGoalRunsPreservingNewerWrites(
        hostId,
        step3a,
        [oldServerGoal],
        writeVers2,
        committed2,
        {
          writeVersions: new Map<string, number>([['h1::g1', 1]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 19
        },
        inFlight3,
        stashed3
      );
      expect(stashed3.get('h1::g1')?.present).assertFalse();
      inFlight3.delete('h1::g1');
      const final3 = applyPendingServerGoalOnWriteFailure(
        hostId,
        'g1',
        step3b,
        committed2,
        inFlight3,
        stashed3
      );
      expect(final3.length).assertEqual(0);

      // R6-05 Case 4: Confirmed edit (committed=1) MUST NOT be rolled back by an older empty list!
      const committed4: Map<string, number> = new Map<string, number>([['h1::g1', 1]]);
      const inFlight4: Map<string, number> = new Map<string, number>();
      const confirmedGoal = makeGoal('g1', 'running', 1000, 2500, null);
      confirmedGoal.objective = 'confirmed edit';
      const afterStaleEmpty = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [confirmedGoal],
        [],
        writeVers2,
        committed4,
        {
          writeVersions: new Map<string, number>([['h1::g1', 0]]),
          committedVersions: new Map<string, number>([['h1::g1', 0]]),
          readSeq: 21
        },
        inFlight4
      );
      expect(afterStaleEmpty.length).assertEqual(1);
      expect(afterStaleEmpty[0].objective).assertEqual('confirmed edit');

      // R6-03: 3-snapshot disconnect sequence never promotes optimistic row to confirmed
      // Snapshot 1 (pre-disconnect optimistic) -> keep_unchanged
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false, true, false)
      ).assertEqual('keep_unchanged');
      // Snapshot 2 (post-disconnect still optimistic) -> keep_unchanged
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false, true, false)
      ).assertEqual('keep_unchanged');
      // Snapshot 3 (reconnect authoritative empty + rejected) -> mark_failed_retryable (0 cleanup)
      expect(
        reconcileServerQueueMirrorItem(false, false, 'pending_server_confirm', false, false, true)
      ).assertEqual('mark_failed_retryable');
    });

    it('round7ParityRegressions', 0, () => {
      // R7-04: Once authoritative timeline confirms `user_prompt:u_q_<id>` (`seq > 0`), a
      // non-in-flight `failed_retryable` mirror MUST settle to `consumed_cleanup` even if a
      // subsequent HostDetail still carries a stale `rejected_queue_ids` marker; active in-flight
      // ops still defer cleanup until completion.
      expect(
        reconcileServerQueueMirrorItem(false, false, 'failed_retryable', true, false, false)
      ).assertEqual('consumed_cleanup');
      expect(
        reconcileServerQueueMirrorItem(false, false, 'failed_retryable', true, false, true)
      ).assertEqual('consumed_cleanup');
      expect(
        reconcileServerQueueMirrorItem(false, true, 'failed_retryable', true, false, false)
      ).assertEqual('keep_unchanged');
      expect(
        reconcileServerQueueMirrorItem(false, false, 'failed_retryable', false, false, false)
      ).assertEqual('keep_unchanged');

      // R7-06: Shared per-host monotonic `lastAppliedReadSeqByHost` across `automations` and
      // `HostDetail` reads prevents an older `[superseded]` response from resurrecting a Goal
      // already removed by a newer `[]` response after write failure!
      const hostId = 'h_r7_06';
      const origGoal = makeGoal('g_r7', 'running', 1000, 1500, null);
      origGoal.objective = 'original';
      const supersededGoal = makeGoal('g_r7', 'running', 1000, 1600, null);
      supersededGoal.objective = 'superseded';
      const writeVers: Map<string, number> = new Map<string, number>([[`${hostId}::g_r7`, 1]]);
      const committed: Map<string, number> = new Map<string, number>([[`${hostId}::g_r7`, 0]]);
      const inFlight: Map<string, number> = new Map<string, number>([[`${hostId}::g_r7`, 1]]);
      const stashed: Map<string, PendingServerGoalCandidate> =
        new Map<string, PendingServerGoalCandidate>();
      const lastAppliedByHost: Map<string, number> = new Map<string, number>();

      // Automations read started first (readSeq = 1), HostDetail read started second (readSeq = 2).
      const automationsReadStart: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([[`${hostId}::g_r7`, 1]]),
        committedVersions: new Map<string, number>([[`${hostId}::g_r7`, 0]]),
        readSeq: 1
      };
      const hostDetailReadStart: GoalReadStartSnapshot = {
        writeVersions: new Map<string, number>([[`${hostId}::g_r7`, 1]]),
        committedVersions: new Map<string, number>([[`${hostId}::g_r7`, 0]]),
        readSeq: 2
      };

      // Newer HostDetail (readSeq=2) arrives FIRST with `[]` while edit is in flight.
      const afterHostDetail = mergeGoalRunsPreservingNewerWrites(
        hostId,
        [origGoal],
        [],
        writeVers,
        committed,
        hostDetailReadStart,
        inFlight,
        stashed,
        lastAppliedByHost
      );
      expect(afterHostDetail.length).assertEqual(1);
      expect(stashed.get(`${hostId}::g_r7`)?.present).assertFalse();
      expect(lastAppliedByHost.get(hostId)).assertEqual(2);

      // Edit fails -> Goal removed cleanly; watermark stays at 2.
      inFlight.delete(`${hostId}::g_r7`);
      const afterEditReject = applyPendingServerGoalOnWriteFailure(
        hostId,
        'g_r7',
        afterHostDetail,
        committed,
        inFlight,
        stashed,
        lastAppliedByHost
      );
      expect(afterEditReject.length).assertEqual(0);
      expect(lastAppliedByHost.get(hostId)).assertEqual(2);

      // Older automations response (readSeq=1) arrives LAST with `[superseded]` -> MUST be ignored!
      const afterLateAutomations = mergeGoalRunsPreservingNewerWrites(
        hostId,
        afterEditReject,
        [supersededGoal],
        writeVers,
        committed,
        automationsReadStart,
        inFlight,
        stashed,
        lastAppliedByHost
      );
      expect(afterLateAutomations.length).assertEqual(0);
      expect(lastAppliedByHost.get(hostId)).assertEqual(2);

      // A genuinely NEWER complete read (readSeq=3) with a recreated Goal IS accepted cleanly.
      const brandNewGoal = makeGoal('g_r7_new', 'running', 3000, 3100, null);
      brandNewGoal.objective = 'fresh';
      const afterNewerRead = mergeGoalRunsPreservingNewerWrites(
        hostId,
        afterLateAutomations,
        [brandNewGoal],
        writeVers,
        committed,
        {
          writeVersions: new Map<string, number>(),
          committedVersions: new Map<string, number>(),
          readSeq: 3
        },
        inFlight,
        stashed,
        lastAppliedByHost
      );
      expect(afterNewerRead.length).assertEqual(1);
      expect(afterNewerRead[0].goal_id).assertEqual('g_r7_new');
      expect(lastAppliedByHost.get(hostId)).assertEqual(3);
    });

    it('parsesControlOperationStatusDtoVariants', 0, (): void => {
      const firstItem: ControlOperationItemDto = {
        item_index: 0,
        method: 'session/set_mode',
        field: 'mode',
        target_value: '"plan"',
        rpc_id: '101',
        rpc_id_num: 101,
        status: 'applied',
        resolved_at_shim_seq: 42
      };
      const secondItem: ControlOperationItemDto = {
        item_index: 1,
        method: 'session/set_model',
        field: 'model',
        target_value: 'bad-model',
        rpc_id: '102',
        rpc_id_num: 102,
        status: 'rejected',
        error: 'session/set_model rejected (-32602): model unavailable',
        resolved_at_shim_seq: 43
      };
      const partialDto: ControlOperationStatusDto = {
        found: true,
        op_id: 'ctrl_r38_05',
        agent_id: 'ag_1',
        aggregate_status: 'partially_applied',
        error: 'session/set_model rejected (-32602): model unavailable',
        items: [firstItem, secondItem]
      };
      const partialJson = JSON.stringify(partialDto);
      const parsed = JSON.parse(partialJson) as ControlOperationStatusDto;
      expect(parsed.found).assertTrue();
      expect(parsed.op_id).assertEqual('ctrl_r38_05');
      expect(parsed.agent_id).assertEqual('ag_1');
      expect(parsed.aggregate_status).assertEqual('partially_applied');
      expect(parsed.items.length).assertEqual(2);
      const first: ControlOperationItemDto = parsed.items[0];
      const second: ControlOperationItemDto = parsed.items[1];
      expect(first.status).assertEqual('applied');
      expect(first.rpc_id_num).assertEqual(101);
      expect(second.status).assertEqual('rejected');
      expect(second.error ?? '').assertContain('model unavailable');

      const notFoundDto: ControlOperationStatusDto = {
        found: false,
        op_id: 'ctrl_missing',
        aggregate_status: 'not_found',
        items: []
      };
      const notFound = JSON.parse(JSON.stringify(notFoundDto)) as ControlOperationStatusDto;
      expect(notFound.found).assertFalse();
      expect(notFound.aggregate_status).assertEqual('not_found');
      expect(notFound.items.length).assertEqual(0);
    });

    it('routesDiagramAndMathLightboxThroughSingleModalAndYieldsCompactSidePanelOnBack', 0, (): void => {
      // PM-01 regression: on a 390 vp compact phone window with an open side panel
      // (subagent or Markdown file preview), expanding a diagram or formula MUST route through
      // OrbitShellStore's unified `diagram_viewer` Lightbox modal so:
      // 1) the compact side-panel sheet immediately yields (`boundOpen === false`, zero dual-sheet),
      // 2) production `Index.onBackPress()` (`handlePageBackPress`) closes the Lightbox and
      //    preserves side-panel open intent so the panel restores cleanly,
      // 3) stale `presentationId` close/disappear callbacks NEVER dismiss a newer Lightbox or Sheet.
      const store = new OrbitHarmonyStore();
      store.updateWindowSize(390, 844);
      expect(store.shellStore.breakpoint).assertEqual('sm');

      const mdTab: OrbitSidePanelTab = {
        tabId: 'file::h1::/repo::README.md',
        kind: 'file',
        hostId: 'h1',
        agentId: 'ag_1',
        cwd: '/repo',
        path: 'README.md',
        parentHostId: null,
        title: 'README.md',
        closable: true
      };
      store.sidePanelStore.openTab(mdTab, { source: 'user', activate: true });
      const smHost = new OrbitSerializedSheetHost();

      // Initial state: compact side panel open, no modal route active.
      expect(
        syncCompactSidePanelSheetHost(
          smHost,
          true,
          store.sidePanelStore.isOpen,
          store.shellStore.isModalSheetPresented
        )
      ).assertTrue();
      const panelPresId1 = smHost.activePresentationId;
      expect(panelPresId1 > 0).assertTrue();
      expect(smHost.onAppear(panelPresId1)).assertTrue();
      expect(store.shellStore.modalRoute === null).assertTrue();
      expect(store.shellStore.isModalSheetPresented).assertFalse();
      expect(store.isSidePanelActuallyVisible()).assertTrue();

      // 1. Diagram expand path (same store entry called by DiagramBlockView.openLightbox).
      const diagramSvg = '<svg viewBox="0 0 100 40"><rect width="100" height="40"/></svg>';
      const diagId = store.openDiagramViewerModal(
        'mermaid',
        'mermaid',
        'graph TD; A-->B',
        diagramSvg,
        'Mermaid'
      );
      expect(diagId > 0).assertTrue();
      expect(store.shellStore.modalRoute?.kind ?? '').assertEqual('diagram_viewer');
      expect(store.shellStore.modalRoute?.lightboxContentKind ?? '').assertEqual('diagram');
      expect(store.shellStore.modalRoute?.diagramSvg ?? '').assertEqual(diagramSvg);
      // Lightbox HTML is built lazily inside OrbitWebviewHost from `diagramSvg` to avoid duplicate multi-MiB copies in modalRoute.
      expect(store.shellStore.modalRoute?.lightboxHtml ?? '').assertEqual('');
      expect(store.shellStore.isLightboxPresented).assertTrue();
      expect(store.shellStore.isSheetModalPresented).assertFalse();
      expect(store.shellStore.isModalSheetPresented).assertTrue();
      expect(store.shellStore.activeLightboxPresentationId).assertEqual(diagId);
      expect(store.isSidePanelActuallyVisible()).assertFalse();

      // Compact side panel immediately yields (no dual-sheet parallel binding) while retaining open intent.
      expect(
        syncCompactSidePanelSheetHost(
          smHost,
          true,
          store.sidePanelStore.isOpen,
          store.shellStore.isModalSheetPresented
        )
      ).assertFalse();
      expect(smHost.boundOpen).assertFalse();
      expect(store.sidePanelStore.isOpen).assertTrue();

      // Production Index.onBackPress() closes Lightbox and preserves side-panel open intent.
      expect(store.handlePageBackPress()).assertTrue();
      expect(store.shellStore.isLightboxPresented).assertFalse();
      expect(store.shellStore.isModalSheetPresented).assertFalse();
      expect(store.shellStore.modalRoute === null).assertTrue();
      expect(store.shellStore.activeLightboxPresentationId).assertEqual(0);
      expect(store.sidePanelStore.isOpen).assertTrue();
      expect(store.isSidePanelActuallyVisible()).assertTrue();

      // Once the yielded panel sheet completes native disappear, compact panel restores cleanly.
      expect(smHost.onDisappear(panelPresId1)).assertFalse();
      expect(
        syncCompactSidePanelSheetHost(
          smHost,
          true,
          store.sidePanelStore.isOpen,
          store.shellStore.isModalSheetPresented
        )
      ).assertTrue();
      const panelPresId2 = smHost.activePresentationId;
      expect(panelPresId2 > panelPresId1).assertTrue();
      expect(smHost.onAppear(panelPresId2)).assertTrue();

      // 2. Formula (Math) expand path (same store entry called by RichMarkdownView).
      const mathMl = '<math><mfrac><mn>1</mn><mn>2</mn></mfrac></math>';
      const mathId = store.openMathLightbox('\\frac{1}{2}', mathMl, true);
      expect(mathId > diagId).assertTrue();
      expect(store.shellStore.modalRoute?.kind ?? '').assertEqual('diagram_viewer');
      expect(store.shellStore.modalRoute?.lightboxContentKind ?? '').assertEqual('math');
      expect(store.shellStore.modalRoute?.diagramSource ?? '').assertEqual('\\frac{1}{2}');
      expect(store.shellStore.modalRoute?.lightboxHtml ?? '').assertContain(mathMl);
      expect(store.shellStore.isLightboxPresented).assertTrue();
      expect(store.shellStore.isSheetModalPresented).assertFalse();
      expect(store.shellStore.isModalSheetPresented).assertTrue();
      expect(store.shellStore.activeLightboxPresentationId).assertEqual(mathId);
      expect(store.isSidePanelActuallyVisible()).assertFalse();

      // Compact side panel yields immediately on formula expand as well.
      expect(
        syncCompactSidePanelSheetHost(
          smHost,
          true,
          store.sidePanelStore.isOpen,
          store.shellStore.isModalSheetPresented
        )
      ).assertFalse();
      expect(smHost.boundOpen).assertFalse();
      expect(store.sidePanelStore.isOpen).assertTrue();

      // Back closes formula Lightbox while keeping side-panel open intent intact.
      expect(store.handlePageBackPress()).assertTrue();
      expect(store.shellStore.isLightboxPresented).assertFalse();
      expect(store.shellStore.isModalSheetPresented).assertFalse();
      expect(store.shellStore.modalRoute === null).assertTrue();
      expect(store.sidePanelStore.isOpen).assertTrue();
      expect(smHost.onDisappear(panelPresId2)).assertFalse();
      expect(
        syncCompactSidePanelSheetHost(
          smHost,
          true,
          store.sidePanelStore.isOpen,
          store.shellStore.isModalSheetPresented
        )
      ).assertTrue();

      // 3. Stale presentationId disappear/close callbacks MUST NOT dismiss a newer Lightbox or Sheet.
      const swapDiagId = store.openDiagramLightbox(
        'Arch',
        '<svg><circle r="5"/></svg>',
        'graph LR; X-->Y',
        false
      );
      expect(swapDiagId > mathId).assertTrue();
      const swapMathId = store.openMathLightbox('E=mc^2', '<math>E=mc^2</math>', false);
      expect(swapMathId > swapDiagId).assertTrue();
      expect(store.shellStore.activeLightboxPresentationId).assertEqual(swapMathId);

      // Late disappear/close from the superseded diagram Lightbox is ignored.
      expect(store.closeWebviewLightbox(swapDiagId)).assertFalse();
      expect(store.shellStore.closeModalByPresentationId(swapDiagId)).assertFalse();
      expect(store.shellStore.isLightboxPresented).assertTrue();
      expect(store.shellStore.activeLightboxPresentationId).assertEqual(swapMathId);
      expect(store.shellStore.modalRoute?.lightboxContentKind ?? '').assertEqual('math');

      // Matching presentationId closes the active formula Lightbox cleanly.
      expect(store.closeWebviewLightbox(swapMathId)).assertTrue();
      expect(store.shellStore.isLightboxPresented).assertFalse();
      expect(store.shellStore.modalRoute === null).assertTrue();

      // Late Lightbox disappear after opening a standard Sheet MUST NOT dismiss the newer Sheet.
      const searchSheetId = store.shellStore.openModal({ kind: 'global_search', hostId: 'h1' });
      expect(store.shellStore.onModalSheetAppear(searchSheetId)).assertTrue();
      expect(store.closeWebviewLightbox(swapMathId)).assertFalse();
      expect(store.shellStore.closeModalByPresentationId(swapMathId)).assertFalse();
      expect(store.shellStore.isSheetModalPresented).assertTrue();
      expect(store.shellStore.modalRoute?.kind ?? '').assertEqual('global_search');

      // Back closes the standard Sheet first, then a second Back dismisses the 390 vp side panel.
      expect(store.handlePageBackPress()).assertTrue();
      expect(store.shellStore.isSheetModalPresented).assertFalse();
      expect(store.shellStore.onModalSheetDisappear(searchSheetId)).assertFalse();
      expect(store.sidePanelStore.isOpen).assertTrue();
      expect(store.handlePageBackPress()).assertTrue();
      expect(store.sidePanelStore.isOpen).assertFalse();
    });

    it('desktopParityActiveTurnKeyNeverFlickersMidTurn', 0, () => {
      // 1. Mid-turn gap between tool calls (hasActiveItem=false while foreground running) MUST stay active
      const runningGap: ActiveTurnAgentStatusInput = {
        isRunning: true,
        statusState: 'running',
        statusLabel: 'Working',
        hasBackgroundTasks: false,
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', runningGap, false, false)).assertEqual('turn-9');

      // 2. Awaiting permission or clarifying question MUST stay active so footer does not flash
      const awaitingPerm: ActiveTurnAgentStatusInput = {
        isRunning: false,
        statusState: 'awaiting_permission',
        statusLabel: 'Awaiting approval',
        hasBackgroundTasks: false,
        isAwaitingPermission: true,
        hasPendingPermissions: true,
        hasPendingQuestions: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', awaitingPerm, false, false)).assertEqual('turn-9');

      const pendingQuestion: ActiveTurnAgentStatusInput = {
        isRunning: false,
        statusState: 'idle',
        statusLabel: 'Idle',
        hasBackgroundTasks: false,
        isAwaitingPermission: false,
        hasPendingPermissions: false,
        hasPendingQuestions: true
      };
      expect(resolveActiveTurnKeyFromState('turn-9', pendingQuestion, false, false)).assertEqual('turn-9');

      // 3. Initializing agent MUST stay active
      const initializing: ActiveTurnAgentStatusInput = {
        isRunning: false,
        statusState: 'initializing',
        statusLabel: 'Starting',
        hasBackgroundTasks: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', initializing, false, false)).assertEqual('turn-9');

      // 4. Out-of-order delta where assistant reply is still streaming=true MUST stay active
      const idleWhileStreaming: ActiveTurnAgentStatusInput = {
        isRunning: false,
        statusState: 'idle',
        statusLabel: 'Idle',
        hasBackgroundTasks: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', idleWhileStreaming, false, true)).assertEqual('turn-9');
      expect(resolveActiveTurnKeyFromState('turn-9', idleWhileStreaming, false, false)).assertEqual('');

      // 5. Background-waiting MUST settle (never stay phantom-active even if stale flags remain)
      const bgWaiting: ActiveTurnAgentStatusInput = {
        isRunning: true,
        statusState: 'running',
        statusLabel: 'Running (1 background task)',
        hasBackgroundTasks: true,
        isAwaitingPermission: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', bgWaiting, true, true)).assertEqual('');

      // 6. Closed / error agent MUST settle
      const closedAgent: ActiveTurnAgentStatusInput = {
        isRunning: false,
        statusState: 'closed',
        statusLabel: 'Closed',
        hasBackgroundTasks: false
      };
      expect(resolveActiveTurnKeyFromState('turn-9', closedAgent, true, true)).assertEqual('');

      // 7. Null agent fallback (cold optimistic turn before host detail hydrates)
      expect(resolveActiveTurnKeyFromState('turn-9', null, true, false)).assertEqual('turn-9');
      expect(resolveActiveTurnKeyFromState('turn-9', null, false, true)).assertEqual('turn-9');
      expect(resolveActiveTurnKeyFromState('turn-9', null, false, false)).assertEqual('');
      expect(resolveActiveTurnKeyFromState('', runningGap, true, true)).assertEqual('');
    });

    it('desktopParityTurnFooterVisibilityForkSeqAndNoStartedAtFallback', 0, () => {
      const zeroCounts: TurnWorkCountsDto = {
        edited_file_count: 0,
        created_file_count: 0,
        command_count: 0,
        read_file_count: 0,
        search_count: 0,
        subagent_count: 0,
        mcp_server_count: 0,
        other_tool_count: 0,
        thought_count: 0,
        narration_count: 0,
        action_steps: 0,
        total_steps: 0,
        failed_count: 0,
        denied_count: 0,
        unrecovered_failure_count: 0,
        additions: 0,
        deletions: 0
      };

      expect(isHiddenWakeupLabel('Waiting for a peer')).assertTrue();
      expect(isHiddenWakeupLabel('Resumed from background task')).assertTrue();
      expect(isHiddenWakeupLabel('Peer resumed')).assertFalse();

      // 1. Prompt-only turn (no assistant body yet) MUST NOT render a phantom footer
      const promptOnlyTurn = new OrbitStageTurnModel({
        key: 'turn-prompt-only',
        turn_index: 0,
        anchor_seq: 10,
        user_prompt: { item_type: 'user_prompt', seq: 10, text: 'hello' },
        is_compaction_command: false,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        last_assistant_reply: null,
        notices: [],
        live_segments: [],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000000000,
        completed_at_ms: null
      });
      expect(hasVisibleTurnBody(promptOnlyTurn)).assertFalse();
      expect(resolveTurnFooterModel(promptOnlyTurn, {
        isActive: false,
        isLastTurn: true,
        canFork: true
      }) === null).assertTrue();

      // 2. Hidden wakeup & hidden agent_message turns MUST NOT render footers
      const hiddenWakeupTurn = new OrbitStageTurnModel({
        key: 'turn-hidden-wakeup',
        turn_index: 1,
        anchor_seq: 11,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [{ kind: 'wakeup', key: 'wk-1', label: 'Waiting for background task' }],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000001000,
        completed_at_ms: 1700000002000
      });
      expect(resolveTurnFooterModel(hiddenWakeupTurn, {
        isActive: false,
        isLastTurn: false,
        canFork: true
      }) === null).assertTrue();

      const hiddenAgentMsgTurn = new OrbitStageTurnModel({
        key: 'turn-hidden-msg',
        turn_index: 2,
        anchor_seq: 12,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [{
          kind: 'agent_message',
          key: 'am-1',
          item: {
            item_type: 'agent_message',
            seq: 12,
            visibility: 'hidden',
            text: 'routine callback'
          }
        }],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000003000,
        completed_at_ms: 1700000004000
      });
      expect(resolveTurnFooterModel(hiddenAgentMsgTurn, {
        isActive: false,
        isLastTurn: false,
        canFork: true
      }) === null).assertTrue();

      // 3. Compaction marker turn MUST NOT render footer
      const compactionMarkerTurn = new OrbitStageTurnModel({
        key: 'turn-compact',
        turn_index: 3,
        anchor_seq: 13,
        user_prompt: null,
        is_compaction_command: true,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: '',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        notices: [],
        live_segments: [{ kind: 'compaction', key: 'c-13', label: 'Context compacted' }],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000005000,
        completed_at_ms: 1700000006000
      });
      expect(isCompactionMarkerTurn(compactionMarkerTurn)).assertTrue();
      expect(resolveTurnFooterModel(compactionMarkerTurn, {
        isActive: false,
        isLastTurn: true,
        canFork: true
      }) === null).assertTrue();

      // 4. Settled multi-step turn: uses max seq (24, NOT anchor_seq 10), trims last_assistant_reply,
      //    does NOT fall back to started_at_ms when completed_at_ms is null, and hides while active
      const replyItem: TimelineItemDto = {
        item_type: 'assistant_message',
        seq: 24,
        item_id: 'msg-24',
        text: '  Finished work  ',
        streaming: false
      };
      const multiStepTurn = new OrbitStageTurnModel({
        key: 'turn-settled',
        turn_index: 4,
        anchor_seq: 10,
        user_prompt: { item_type: 'user_prompt', seq: 10, text: 'fix it' },
        is_compaction_command: false,
        folded_steps: [{ item_type: 'tool_call', seq: 18, item_id: 'tc-18', status: 'completed' }],
        work_counts: zeroCounts,
        work_summary_label: 'Ran command',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: null,
        terminal_reply: null,
        last_assistant_reply: replyItem,
        notices: [],
        live_segments: [
          { kind: 'step_group', key: 'sg-1', items: [{ item_type: 'tool_call', seq: 18, status: 'completed' }] },
          { kind: 'assistant_message', key: 'msg-24', item: replyItem }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000010000,
        completed_at_ms: null
      });

      expect(hasStreamingAssistantMessage(multiStepTurn)).assertFalse();
      expect(resolveTurnForkUpToSeq(multiStepTurn)).assertEqual(24);

      // Hidden while active
      expect(resolveTurnFooterModel(multiStepTurn, {
        isActive: true,
        isLastTurn: true,
        canFork: true
      }) === null).assertTrue();

      // Settled without completedAtMs: NO startedAtMs fallback!
      const footerNoTime = resolveTurnFooterModel(multiStepTurn, {
        isActive: false,
        isLastTurn: false,
        canFork: true
      });
      expect(footerNoTime !== null).assertTrue();
      if (footerNoTime !== null) {
        expect(footerNoTime.replyText).assertEqual('Finished work');
        expect(footerNoTime.forkUpToSeq).assertEqual(24);
        expect(footerNoTime.showFork).assertTrue();
        expect(footerNoTime.completedAtMs).assertEqual(0);
      }

      // Settled with completedAtMs
      multiStepTurn.completedAtMs = 1700000055000;
      const footerWithTime = resolveTurnFooterModel(multiStepTurn, {
        isActive: false,
        isLastTurn: true,
        canFork: false
      });
      expect(footerWithTime !== null).assertTrue();
      if (footerWithTime !== null) {
        expect(footerWithTime.completedAtMs).assertEqual(1700000055000);
        expect(footerWithTime.showFork).assertFalse();
      }
    });

    it('suppresses hidden background-resume wakeup dividers and collapses duplicate wakeups in projected stage rows', 0, () => {
      const zeroCounts: TurnWorkCountsDto = {
        edited_file_count: 0,
        created_file_count: 0,
        command_count: 1,
        read_file_count: 0,
        search_count: 0,
        subagent_count: 0,
        mcp_server_count: 0,
        other_tool_count: 0,
        thought_count: 0,
        narration_count: 0,
        action_steps: 1,
        total_steps: 1,
        failed_count: 0,
        denied_count: 0,
        unrecovered_failure_count: 0,
        additions: 0,
        deletions: 0
      };
      const replyItem: TimelineItemDto = {
        item_type: 'assistant_message',
        seq: 30,
        text: 'Completed after background task',
        streaming: false
      };
      const turn = new OrbitStageTurnModel({
        key: 'turn-bg-resume-parity',
        turn_index: 0,
        anchor_seq: 20,
        user_prompt: { item_type: 'user_prompt', seq: 20, text: 'Run build' },
        is_compaction_command: false,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: 'Ran 1 command',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: 4000,
        terminal_reply: replyItem,
        last_assistant_reply: replyItem,
        notices: [],
        live_segments: [
          { kind: 'step_group', key: 'sg-1', items: [{ item_type: 'tool_call', seq: 21, status: 'completed' }] },
          { kind: 'wakeup', key: 'wk-wait', label: 'Waiting for background task' },
          { kind: 'wakeup', key: 'wk-resume', label: 'Resumed from background task' },
          { kind: 'wakeup', key: 'wk-empty', label: '   ' },
          { kind: 'wakeup', key: 'wk-peer-1', label: 'Peer resumed' },
          { kind: 'wakeup', key: 'wk-peer-2', label: 'peer resumed' },
          { kind: 'assistant_message', key: 'msg-30', item: replyItem }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000020000,
        completed_at_ms: 1700000024000
      });

      const filtered = filterVisibleDisplaySegments(turn.displaySegments);
      expect(filtered.length).assertEqual(3);
      expect(filtered[0].kind).assertEqual('step_group');
      expect(filtered[1].kind).assertEqual('wakeup');
      expect(filtered[1].label).assertEqual('Peer resumed');
      expect(filtered[2].kind).assertEqual('assistant_message');

      const rows = projectTurnToStageRows(turn, {
        turnListIndex: 0,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: true,
        loadingOlderAtTop: false
      });
      let wakeupRows = 0;
      let sawBgResume = false;
      for (let i = 0; i < rows.length; i++) {
        if (rows[i].kind === 'notice_divider' && rows[i].dividerSubKind === 'wakeup') {
          wakeupRows += 1;
          if (rows[i].dividerLabel.toLowerCase().includes('resumed from background task')) {
            sawBgResume = true;
          }
        }
      }
      expect(sawBgResume).assertFalse();
      expect(wakeupRows).assertEqual(1);

      // A turn with ONLY hidden wakeups between step_group and final reply must emit zero wakeup rows
      const resumeOnlyTurn = new OrbitStageTurnModel({
        key: 'turn-bg-resume-only',
        turn_index: 1,
        anchor_seq: 40,
        user_prompt: { item_type: 'user_prompt', seq: 40, text: 'Check result' },
        is_compaction_command: false,
        folded_steps: [],
        work_counts: zeroCounts,
        work_summary_label: 'Ran 1 command',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: 2000,
        terminal_reply: replyItem,
        last_assistant_reply: replyItem,
        notices: [],
        live_segments: [
          { kind: 'step_group', key: 'sg-2', items: [{ item_type: 'tool_call', seq: 41, status: 'completed' }] },
          { kind: 'wakeup', key: 'wk-resume-only', label: 'Resumed from background task' },
          { kind: 'assistant_message', key: 'msg-42', item: replyItem }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1700000040000,
        completed_at_ms: 1700000042000
      });
      const resumeOnlyRows = projectTurnToStageRows(resumeOnlyTurn, {
        turnListIndex: 1,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: true,
        loadingOlderAtTop: false
      });
      for (let i = 0; i < resumeOnlyRows.length; i++) {
        expect(
          resumeOnlyRows[i].kind === 'notice_divider' && resumeOnlyRows[i].dividerSubKind === 'wakeup'
        ).assertFalse();
      }
    });

    it('stage_file_hyperlinks_parse_and_resolve_with_line_ranges', 0, () => {
      // file:// URI with GitHub-style line range
      const fileUri = parseStageLinkTarget('file:///Users/jess/Code/orbit/apps/harmony/Foo.ets#L12-L40');
      expect(fileUri !== null).assertTrue();
      expect(fileUri!.kind).assertEqual('file');
      expect(fileUri!.rawPath).assertEqual('/Users/jess/Code/orbit/apps/harmony/Foo.ets');
      expect(fileUri!.startLine).assertEqual(12);
      expect(fileUri!.endLine).assertEqual(40);
      expect(
        resolveStageFileLinkPath(fileUri!.rawPath, '/Users/jess/Code/orbit')
      ).assertEqual('apps/harmony/Foo.ets');

      // Editor URI with encoded space + :line:col
      const vscodeUri = parseStageLinkTarget('vscode://file//Users/jess/Code/orbit/src/my%20file.rs:55:2');
      expect(vscodeUri !== null).assertTrue();
      expect(vscodeUri!.kind).assertEqual('file');
      expect(vscodeUri!.rawPath).assertEqual('/Users/jess/Code/orbit/src/my file.rs');
      expect(vscodeUri!.startLine).assertEqual(55);
      expect(vscodeUri!.endLine).assertEqual(null);

      // Shortened basename resolves uniquely against cached workspace file list
      const cached: string[] = [
        'apps/harmony/entry/src/main/ets/components/automations/OrbitAutomationsPage.ets',
        'apps/harmony/entry/src/main/ets/components/settings/OrbitSettingsRoot.ets',
        'crates/a/lib.rs',
        'crates/b/lib.rs'
      ];
      expect(
        resolveStageFileLinkPath('OrbitAutomationsPage.ets', '/Users/jess/Code/orbit', cached)
      ).assertEqual('apps/harmony/entry/src/main/ets/components/automations/OrbitAutomationsPage.ets');
      // Ambiguous basename keeps original relative path instead of guessing wrong file
      expect(
        resolveStageFileLinkPath('lib.rs', '/Users/jess/Code/orbit', cached)
      ).assertEqual('lib.rs');

      // External URL, anchor, and unsafe scheme handling
      const web = parseStageLinkTarget('https://orbit.dev/docs');
      expect(web !== null && web.kind === 'external' && web.url === 'https://orbit.dev/docs').assertTrue();
      const anchor = parseStageLinkTarget('#section-2');
      expect(anchor !== null && anchor.kind === 'anchor').assertTrue();
      expect(parseStageLinkTarget('javascript:alert(1)') === null).assertTrue();
    });

    it('compact_side_panel_title_maps_tool_kinds_and_in_place_file_preview', 0, () => {
      const makeTab = (kind: OrbitSidePanelKind, tabId: string, title: string): OrbitSidePanelTab => ({
        tabId: tabId,
        kind: kind,
        hostId: 'h1',
        agentId: 'a1',
        cwd: '/Users/jess/Code/orbit',
        path: kind === 'file' ? 'README.md' : null,
        parentHostId: null,
        parentAgentId: null,
        title: title,
        closable: true
      });

      const fileTitle = resolveCompactSidePanelTitle(makeTab('file', 'file:1', 'README.md'), false);
      const filesInPlaceTitle = resolveCompactSidePanelTitle(makeTab('files', 'files:1', 'Files'), true);
      const filesListTitle = resolveCompactSidePanelTitle(makeTab('files', 'files:1', 'Files'), false);
      const reviewTitle = resolveCompactSidePanelTitle(makeTab('review', 'review:1', 'Review'), false);
      const termTitle = resolveCompactSidePanelTitle(makeTab('terminal', 'term:1', 'Terminal'), false);
      const namedSubagentTitle = resolveCompactSidePanelTitle(
        makeTab('subagent', 'sub:child-1', 'Codebase Auditor'),
        false
      );
      const namedPeerTitle = resolveCompactSidePanelTitle(
        makeTab('peer', 'peer:1', '@designer'),
        false
      );

      expect(typeof fileTitle !== 'string').assertTrue();
      expect(typeof filesInPlaceTitle !== 'string').assertTrue();
      expect(typeof filesListTitle !== 'string').assertTrue();
      expect(typeof reviewTitle !== 'string').assertTrue();
      expect(typeof termTitle !== 'string').assertTrue();
      expect(namedSubagentTitle).assertEqual('Codebase Auditor');
      expect(namedPeerTitle).assertEqual('@designer');
    });

    it('sheet_nested_scroll_hands_off_backward_overscroll_to_bindsheet', 0, () => {
      // Must NEVER revert to SELF_ONLY — at scroll top, downward drag must hand off to parent bindSheet.
      expect(ORBIT_SHEET_NESTED_SCROLL.scrollForward).assertEqual(NestedScrollMode.PARENT_FIRST);
      expect(ORBIT_SHEET_NESTED_SCROLL.scrollBackward).assertEqual(NestedScrollMode.SELF_FIRST);
    });

    it('virtual_code_data_source_indexes_full_file_highlights_pages_in_place_and_stitches_chunks', 0, () => {
      // 1. Safe UTF-16 surrogate clipping never splits an emoji pair
      const emojiStr = `${'a'.repeat(5)}🚀tail`;
      const clippedEmoji = clipSafeUtf16(emojiStr, 6);
      expect(clippedEmoji).assertEqual('aaaaa');

      // 2. Full 5,000-line file indexes immediately with zero 250-line cap
      const linesArr: string[] = [];
      for (let i = 1; i <= 5000; i++) {
        linesArr.push(`const line_${i}: number = ${i};`);
      }
      const bigContent = linesArr.join('\n');
      const split = splitCodeContentToLines(bigContent);
      expect(split.lines.length).assertEqual(5000);

      const ds = new OrbitVirtualCodeDataSource();
      const total = ds.reset('sig_big', bigContent, []);
      expect(total).assertEqual(5000);
      expect(ds.totalCount()).assertEqual(5000);

      // 3. On-demand page highlighting upgrades mounted OrbitCodeLineItem in-place with stable rowKey
      const line500 = ds.getData(499);
      const originalKey = line500.rowKey;
      expect(line500.lineNumber).assertEqual(500);
      expect(line500.highlighted).assertFalse();

      const uncovered = ds.getUncoveredPages(480, 520, ORBIT_CODE_HIGHLIGHT_PAGE_LINES);
      expect(uncovered.length > 0).assertTrue();
      const targetPage = Math.floor(499 / ORBIT_CODE_HIGHLIGHT_PAGE_LINES);
      const localLineNumber = (499 - targetPage * ORBIT_CODE_HIGHLIGHT_PAGE_LINES) + 1;
      ds.applyHighlightedPage(
        targetPage,
        [
          {
            line_number: localLineNumber,
            tokens: [
              { text: 'const', fg_hex: '#FF7B72', light_fg_hex: '#CF222E', bold: true, italic: false },
              { text: ' line_500: number = 500;', fg_hex: '', light_fg_hex: '', bold: false, italic: false }
            ]
          }
        ],
        ORBIT_CODE_HIGHLIGHT_PAGE_LINES
      );
      expect(line500.rowKey).assertEqual(originalKey);
      expect(line500.highlighted).assertTrue();
      expect(line500.tokens.length).assertEqual(2);
      expect(line500.tokens[0].text).assertEqual('const');
      expect(ds.isPageHighlighted(targetPage)).assertTrue();

      // 4. Tail chunk merge stitches a mid-line split cleanly and emits DataOperationType.ADD
      const chunkDs = new OrbitVirtualCodeDataSource();
      chunkDs.reset('sig_chunk', 'alpha\nbeta\ngam', []);
      expect(chunkDs.totalCount()).assertEqual(3);
      const splitLineItem = chunkDs.getData(2);
      expect(splitLineItem.tokens[0].text).assertEqual('gam');

      let addedIndex = -1;
      let addedCount = 0;
      const listener: DataChangeListener = {
        onDataReloaded: () => {},
        onDataAdded: () => {},
        onDataAdd: () => {},
        onDataMoved: () => {},
        onDataMove: () => {},
        onDataDeleted: () => {},
        onDataDelete: () => {},
        onDataChanged: () => {},
        onDataChange: () => {},
        onDatasetChange: (ops: DataOperation[]) => {
          for (let i = 0; i < ops.length; i++) {
            if (ops[i].type === DataOperationType.ADD) {
              const addOp = ops[i] as DataAddOperation;
              addedIndex = addOp.index;
              addedCount = addOp.count ?? 0;
            }
          }
        }
      };
      chunkDs.registerDataChangeListener(listener);
      const afterCount = chunkDs.appendMergedContent('alpha\nbeta\ngamma\ndelta\nepsilon\n');
      expect(afterCount).assertEqual(5);
      expect(chunkDs.totalCount()).assertEqual(5);
      expect(splitLineItem.tokens[0].text).assertEqual('gamma');
      expect(chunkDs.getData(3).tokens[0].text).assertEqual('delta');
      expect(chunkDs.getData(4).tokens[0].text).assertEqual('epsilon');
      expect(addedIndex).assertEqual(3);
      expect(addedCount).assertEqual(2);
    });
  });
}
