import { describe, expect, it } from '@ohos/hypium';
import {
  AgentStageDeltaDto,
  AgentStageDeltaRequestDto,
  AgentStagePrependDeltaDto,
  AgentStagePrependRequestDto,
  DiffFileDto,
  PendingPlanApprovalDto,
  PersistedDraftPayloadV1Dto,
  SessionInsightsDto,
  StageTurnDto,
  TimelineItemDto,
  TurnLiveSegmentDto,
  TurnWorkCountsDto
} from '../../../main/ets/model/OrbitTypes';
import {
  OrbitComposerDraftBridge,
  OrbitStageBridge
} from '../../../main/ets/model/OrbitCoreBridge';
import {
  OrbitEventFlushHandler,
  OrbitEventFrameScheduler
} from '../../../main/ets/model/OrbitEventFrameScheduler';
import {
  ORBIT_DRAFTS_STORAGE_KEY,
  OrbitComposerStore,
  composerDraftScopeKey
} from '../../../main/ets/model/stores/OrbitComposerStore';
import {
  OrbitStageSession,
  OrbitStageStore
} from '../../../main/ets/model/stores/OrbitStageStore';
import {
  OrbitStageRow,
  computeOlderPrefetchThresholdRows,
  ensureStageRowListUniqueKeys,
  projectTurnToStageRows
} from '../../../main/ets/model/viewmodels/OrbitStageRows';
import {
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from '../../../main/ets/model/viewmodels/OrbitStageModels';
import { resolveStepGroupReuseId } from '../../../main/ets/components/stage/StageRowViews';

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

function makePermissionItem(seq: number, reqId: string, title: string): TimelineItemDto {
  return {
    item_type: 'permission_request',
    seq: seq,
    request_id: reqId,
    title: title,
    allowed_decisions: ['allow_once', 'allow_always', 'deny']
  };
}

function makeQuestionItem(seq: number, reqId: string, questionText: string): TimelineItemDto {
  return {
    item_type: 'user_question',
    seq: seq,
    request_id: reqId,
    title: 'Clarification',
    questions: [
      {
        id: 'q1',
        header: 'Scope',
        question: questionText,
        options: ['Option A', 'Option B'],
        is_multi_select: false
      }
    ]
  };
}

function makePlanApproval(seq: number, reqId: string, title: string): PendingPlanApprovalDto {
  return {
    seq: seq,
    request_id: reqId,
    title: title,
    plan_markdown: '# Plan\n1. Verify'
  };
}

function makeDiffFile(path: string, additions: number): DiffFileDto {
  return {
    path: path,
    additions: additions,
    deletions: 0,
    lines: [
      {
        kind: 'add',
        old_line: null,
        new_line: 1,
        content: '+const ok = true;'
      }
    ]
  };
}

function makeToolItem(seq: number, callId: string, status: string, title: string): TimelineItemDto {
  return {
    item_type: 'tool_call',
    seq: seq,
    call_id: callId,
    status: status,
    summary_title: title
  };
}

function makeTurn(
  turnKey: string,
  turnIndex: number,
  segments: TurnLiveSegmentDto[],
  hasActiveItem: boolean
): StageTurnDto {
  return {
    key: turnKey,
    turn_index: turnIndex,
    anchor_seq: (turnIndex + 1) * 10,
    user_prompt: {
      item_type: 'user_prompt',
      seq: (turnIndex + 1) * 10,
      text: `Prompt ${turnIndex}`
    },
    is_compaction_command: false,
    folded_steps: [],
    work_counts: emptyWorkCounts(),
    work_summary_label: 'Worked',
    work_summary_live_label: 'Working',
    work_summary_includes_failure: false,
    thought_duration_ms: null,
    turn_duration_ms: null,
    terminal_reply: null,
    notices: [],
    live_segments: segments,
    turn_diffs: [],
    has_error: false,
    has_unrecovered_error: false,
    has_active_item: hasActiveItem,
    started_at_ms: 1700000000000,
    completed_at_ms: null
  };
}

function makeDelta(
  revision: number,
  auxRevision: number,
  auxUnchanged: boolean,
  reset: boolean,
  replaceFrom: number,
  changedTurns: StageTurnDto[],
  totalTurnCount: number,
  perms: TimelineItemDto[],
  questions: TimelineItemDto[],
  plan: PendingPlanApprovalDto | null,
  diffs: DiffFileDto[],
  insights: SessionInsightsDto | undefined
): AgentStageDeltaDto {
  return {
    revision: revision,
    host_id: 'host-1',
    agent: null,
    replace_from_turn_index: replaceFrom,
    window_start_turn_index: 0,
    changed_turns: changedTurns,
    total_turn_count: totalTurnCount,
    pending_permissions: perms,
    pending_questions: questions,
    pending_plan_approval: plan,
    session_turn_diffs: diffs,
    insights: insights,
    latest_seq: revision * 10,
    reset: reset,
    aux_revision: auxRevision,
    aux_unchanged: auxUnchanged,
    has_older_turns: false,
    has_older_history: false
  };
}

class FakeDraftBridge implements OrbitComposerDraftBridge {
  public readonly storage: Map<string, string> = new Map<string, string>();
  public setCalls: number = 0;
  public deleteCalls: number = 0;

  getComposerDraftJson(draftKey: string): string | null {
    const val = this.storage.get(draftKey);
    return val !== undefined ? val : null;
  }

  setComposerDraft(draftKey: string, draftJson: string): void {
    this.setCalls += 1;
    this.storage.set(draftKey, draftJson);
  }

  deleteComposerDraft(draftKey: string): void {
    this.deleteCalls += 1;
    this.storage.delete(draftKey);
  }
}

class FakeStageBridge implements OrbitStageBridge {
  public readonly requests: AgentStageDeltaRequestDto[] = [];
  private nextRevision: number = 10;

  async agentStageDeltaByRequestJsonAsync(reqJson: string): Promise<string> {
    const parsed = JSON.parse(reqJson) as AgentStageDeltaRequestDto;
    this.requests.push(parsed);
    const rev = this.nextRevision;
    this.nextRevision += 1;
    const isFull = parsed.since_revision === 0;
    const turn = makeTurn(
      'turn-0',
      0,
      [
        {
          kind: 'step_group',
          key: 'seg-work-0',
          items: [makeToolItem(rev, 'call-1', 'running', `Step ${rev}`)],
          has_running_step: true,
          has_following_content: false
        }
      ],
      true
    );
    const delta = makeDelta(
      rev,
      1,
      !isFull,
      isFull,
      0,
      [turn],
      1,
      isFull ? [makePermissionItem(100, 'perm-1', 'Allow shell')] : [],
      [],
      null,
      [],
      undefined
    );
    return JSON.stringify(delta);
  }

  agentStageTurnsSliceJson(
    _hostId: string,
    _agentId: string,
    _startTurnIndex: number,
    _count: number
  ): string {
    return '[]';
  }

  loadOlderAgentTimeline(_hostId: string, _agentId: string, _limitEvents: number): boolean {
    return false;
  }
}

class OlderPaginationTestBridge implements OrbitStageBridge {
  public remoteLoadCalls: number = 0;
  public readonly recordedReqs: AgentStageDeltaRequestDto[] = [];

  async agentStageDeltaByRequestJsonAsync(reqJson: string): Promise<string> {
    const parsed = JSON.parse(reqJson) as AgentStageDeltaRequestDto;
    this.recordedReqs.push(parsed);
    const turns = [
      makeTurn('turn-remote-0', 0, [], false),
      makeTurn('turn-local-0', 1, [], false),
      makeTurn('turn-tail-0', 2, [], false)
    ];
    const d: AgentStageDeltaDto = {
      revision: 3,
      host_id: 'host-1',
      agent: null,
      replace_from_turn_index: 0,
      changed_turns: turns,
      total_turn_count: 3,
      pending_permissions: [],
      pending_questions: [],
      pending_plan_approval: null,
      session_turn_diffs: [],
      latest_seq: 30,
      reset: true,
      aux_revision: 1,
      aux_unchanged: false,
      window_start_turn_index: 0,
      has_older_turns: false,
      has_older_history: false,
      oldest_loaded_seq: 1
    };
    return JSON.stringify(d);
  }

  agentStageTurnsSliceJson(
    _hostId: string,
    _agentId: string,
    startTurnIndex: number,
    count: number
  ): string {
    if (startTurnIndex === 0 && count === 1) {
      return JSON.stringify([makeTurn('turn-local-0', 0, [], false)]);
    }
    return '[]';
  }

  loadOlderAgentTimeline(_hostId: string, _agentId: string, _limitEvents: number): boolean {
    this.remoteLoadCalls += 1;
    return true;
  }
}

class PrependDeltaTestBridge implements OrbitStageBridge {
  public asyncRemoteLoadCalls: number = 0;
  public fullDeltaCalls: number = 0;
  public readonly recordedPrependReqs: AgentStagePrependRequestDto[] = [];

  async agentStageDeltaByRequestJsonAsync(_reqJson: string): Promise<string> {
    this.fullDeltaCalls += 1;
    return JSON.stringify(
      makeDelta(99, 1, false, true, 0, [], 0, [], [], null, [], undefined)
    );
  }

  async agentStagePrependDeltaJsonAsync(reqJson: string): Promise<string> {
    const parsed = JSON.parse(reqJson) as AgentStagePrependRequestDto;
    this.recordedPrependReqs.push(parsed);
    const out: AgentStagePrependDeltaDto = {
      revision: parsed.since_revision + 1,
      host_id: parsed.host_id,
      agent: null,
      fallback_full: false,
      replace_head_count: 1,
      prepended_turns: [
        makeTurn('turn-old-0', 0, [], false),
        makeTurn('turn-old-1', 1, [], false),
        makeTurn(parsed.known_first_turn_key, 2, [], false)
      ],
      tail_replace_from_turn_index: 4,
      tail_changed_turns: [],
      total_turn_count: 4,
      window_start_turn_index: 0,
      has_older_turns: false,
      has_older_history: false,
      oldest_loaded_seq: 1,
      latest_seq: 40,
      aux_revision: parsed.since_aux_revision ?? 1,
      aux_unchanged: true,
      pending_permissions: [],
      pending_questions: [],
      pending_plan_approval: null,
      session_turn_diffs: []
    };
    return JSON.stringify(out);
  }

  agentStageTurnsSliceJson(
    _hostId: string,
    _agentId: string,
    _startTurnIndex: number,
    _count: number
  ): string {
    return '[]';
  }

  loadOlderAgentTimeline(_hostId: string, _agentId: string, _limitEvents: number): boolean {
    return false;
  }

  async loadOlderAgentTimelineAsync(
    _hostId: string,
    _agentId: string,
    _limitEvents: number
  ): Promise<boolean> {
    this.asyncRemoteLoadCalls += 1;
    return true;
  }
}

class TestEventFlushHandler implements OrbitEventFlushHandler {
  private readonly stageStore: OrbitStageStore;
  public fleetDirtyCount: number = 0;
  public resyncCallCount: number = 0;
  public pendingFetch: Promise<boolean> = Promise.resolve(false);

  constructor(stageStore: OrbitStageStore) {
    this.stageStore = stageStore;
  }

  getSelectedHostId(): string {
    return 'host-1';
  }

  isStageScopeVisible(hostId: string, agentId: string): boolean {
    return hostId === 'host-1' && agentId === 'agent-1';
  }

  isGitScopeVisible(_hostId: string, _cwd: string): boolean {
    return false;
  }

  isTerminalScopeVisible(_hostId: string, _slot: number): boolean {
    return false;
  }

  onFleetDirty(): void {
    this.fleetDirtyCount += 1;
  }

  onBriefingDirty(): void {
  }

  onSelectedHostDirty(_hostId: string): void {
  }

  onBackgroundHostDirty(_hostId: string): void {
  }

  onVisibleTimelineDirty(hostId: string, agentId: string): void {
    const sess = this.stageStore.getOrCreateSession(hostId, agentId);
    this.pendingFetch = this.stageStore.fetchIncremental(sess, 24);
  }

  onBackgroundTimelineDirty(_hostId: string, _agentId: string): void {
  }

  onVisibleGitDirty(_hostId: string, _cwd: string): void {
  }

  onBackgroundGitDirty(_hostId: string, _cwd: string): void {
  }

  onVisibleTerminalDirty(_hostId: string, _slot: number): void {
  }

  onResync(): void {
    this.resyncCallCount += 1;
    this.pendingFetch = this.stageStore.resyncActiveSession(24);
  }
}

class ConcurrentSliceAndStreamBridge implements OrbitStageBridge {
  public readonly deltaReqs: AgentStageDeltaRequestDto[] = [];
  public sliceResolver: ((raw: string) => void) | null = null;
  public sliceCalls: number = 0;

  async agentStageDeltaByRequestJsonAsync(reqJson: string): Promise<string> {
    const parsed = JSON.parse(reqJson) as AgentStageDeltaRequestDto;
    this.deltaReqs.push(parsed);
    const updatedTail = makeTurn('turn-11', 11, [], true);
    const delta: AgentStageDeltaDto = {
      revision: 2,
      host_id: parsed.host_id,
      agent: null,
      replace_from_turn_index: 1,
      changed_turns: [updatedTail],
      total_turn_count: 12,
      pending_permissions: [],
      pending_questions: [],
      pending_plan_approval: null,
      session_turn_diffs: [],
      latest_seq: 120,
      reset: false,
      aux_revision: 1,
      aux_unchanged: true,
      window_start_turn_index: parsed.since_window_start_turn_index ?? 10,
      has_older_turns: true,
      has_older_history: true,
      oldest_loaded_seq: 10
    };
    return JSON.stringify(delta);
  }

  agentStageTurnsSliceJson(
    _hostId: string,
    _agentId: string,
    _startTurnIndex: number,
    _count: number
  ): string {
    return '[]';
  }

  agentStageTurnsSliceJsonAsync(
    _hostId: string,
    _agentId: string,
    _startTurnIndex: number,
    _count: number
  ): Promise<string> {
    this.sliceCalls += 1;
    return new Promise<string>((resolve: (value: string) => void): void => {
      this.sliceResolver = resolve;
    });
  }

  loadOlderAgentTimeline(_hostId: string, _agentId: string, _limitEvents: number): boolean {
    return false;
  }
}

export default function orbitStatePr1Test(): void {
  describe('OrbitStatePr1', () => {
    it('auxUnchangedKeepsPending', 0, () => {
      const store = new OrbitStageStore();
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const turn1 = makeTurn('turn-0', 0, [], true);
      const initialDelta = makeDelta(
        1,
        1,
        false,
        true,
        0,
        [turn1],
        1,
        [makePermissionItem(11, 'perm-1', 'Run cargo test')],
        [makeQuestionItem(12, 'q-1', 'Continue?')],
        makePlanApproval(13, 'plan-1', 'Refactor plan'),
        [makeDiffFile('src/main.rs', 5)],
        { detected_local_urls: ['http://127.0.0.1:6868'] }
      );
      expect(store.applyDelta(session, initialDelta, session.generation)).assertTrue();

      const prevPerms = session.pendingPermissions;
      const prevQuestions = session.pendingQuestions;
      const prevPlan = session.pendingPlanApproval;
      const prevDiffs = session.sessionDiffs;
      const prevInsights = session.insights;

      expect(prevPerms.length).assertEqual(1);
      expect(prevQuestions.length).assertEqual(1);
      expect(prevPlan !== null).assertTrue();
      expect(prevDiffs.length).assertEqual(1);
      expect(prevInsights !== null).assertTrue();
      expect(session.auxRevision).assertEqual(1);

      // Streaming delta with aux_unchanged=true and empty aux payloads MUST NOT wipe pending items.
      const streamingDelta = makeDelta(
        2,
        1,
        true,
        false,
        0,
        [makeTurn('turn-0', 0, [], true)],
        1,
        [],
        [],
        null,
        [],
        undefined
      );
      expect(store.applyDelta(session, streamingDelta, session.generation)).assertTrue();

      expect(session.pendingPermissions === prevPerms).assertTrue();
      expect(session.pendingPermissions.length).assertEqual(1);
      expect(session.pendingPermissions[0].requestId).assertEqual('perm-1');
      expect(session.pendingQuestions === prevQuestions).assertTrue();
      expect(session.pendingQuestions.length).assertEqual(1);
      expect(session.pendingPlanApproval === prevPlan).assertTrue();
      expect(session.sessionDiffs === prevDiffs).assertTrue();
      expect(session.insights === prevInsights).assertTrue();
      expect(session.auxRevision).assertEqual(1);
    });

    it('auxChangedAppliesAll', 0, () => {
      const store = new OrbitStageStore();
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const delta1 = makeDelta(
        1,
        1,
        false,
        true,
        0,
        [makeTurn('turn-0', 0, [], true)],
        1,
        [makePermissionItem(11, 'perm-1', 'First approval')],
        [makeQuestionItem(12, 'q-1', 'First question')],
        makePlanApproval(13, 'plan-1', 'Plan 1'),
        [makeDiffFile('a.ets', 2)],
        { detected_local_urls: ['http://localhost:3000'] }
      );
      expect(store.applyDelta(session, delta1, session.generation)).assertTrue();

      // aux_unchanged=false updates all 5 aux fields and auxRevision.
      const delta2 = makeDelta(
        2,
        2,
        false,
        false,
        0,
        [makeTurn('turn-0', 0, [], true)],
        1,
        [
          makePermissionItem(11, 'perm-1', 'First approval'),
          makePermissionItem(21, 'perm-2', 'Second approval')
        ],
        [makeQuestionItem(22, 'q-2', 'Second question')],
        makePlanApproval(23, 'plan-2', 'Plan 2'),
        [makeDiffFile('a.ets', 4), makeDiffFile('b.ets', 7)],
        { detected_local_urls: ['http://localhost:8080'] }
      );
      expect(store.applyDelta(session, delta2, session.generation)).assertTrue();

      expect(session.auxRevision).assertEqual(2);
      expect(session.pendingPermissions.length).assertEqual(2);
      expect(session.pendingPermissions[1].requestId).assertEqual('perm-2');
      expect(session.pendingQuestions.length).assertEqual(1);
      expect(session.pendingQuestions[0].requestId).assertEqual('q-2');
      expect(session.pendingPlanApproval !== null).assertTrue();
      expect(session.pendingPlanApproval?.request_id).assertEqual('plan-2');
      expect(store.activePendingPlanApproval?.request_id).assertEqual('plan-2');
      expect(session.sessionDiffs.length).assertEqual(2);
      expect(session.sessionDiffs[1].path).assertEqual('b.ets');
      expect(session.insights?.detected_local_urls?.[0]).assertEqual('http://localhost:8080');

      // 3rd guard condition: aux_revision mismatch still applies even if aux_unchanged=true.
      const delta3 = makeDelta(
        3,
        3,
        true,
        false,
        0,
        [makeTurn('turn-0', 0, [], false)],
        1,
        [],
        [],
        null,
        [],
        { detected_local_urls: [] }
      );
      expect(store.applyDelta(session, delta3, session.generation)).assertTrue();
      expect(session.auxRevision).assertEqual(3);
      expect(session.pendingPermissions.length).assertEqual(0);
      expect(session.pendingQuestions.length).assertEqual(0);
      expect(session.pendingPlanApproval === null).assertTrue();
      expect(session.sessionDiffs.length).assertEqual(0);
    });

    it('patchReusesTurnIdentity', 0, () => {
      const store = new OrbitStageStore();
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const delta1 = makeDelta(
        1,
        1,
        false,
        true,
        0,
        [
          makeTurn(
            'turn-0',
            0,
            [
              {
                kind: 'step_group',
                key: 'seg-work-0',
                items: [makeToolItem(11, 'call-1', 'running', 'Read file')],
                has_running_step: true,
                has_following_content: false
              }
            ],
            true
          )
        ],
        1,
        [],
        [],
        null,
        [],
        undefined
      );
      expect(store.applyDelta(session, delta1, session.generation)).assertTrue();

      const firstTurnRef = session.turns[0];
      const firstItemRef = session.turns[0].liveSegments[0].items[0];
      firstTurnRef.stepsExpanded = true;
      firstItemRef.detailExpanded = true;

      const delta2 = makeDelta(
        2,
        1,
        true,
        false,
        0,
        [
          makeTurn(
            'turn-0',
            0,
            [
              {
                kind: 'step_group',
                key: 'seg-work-0',
                items: [
                  makeToolItem(11, 'call-1', 'completed', 'Read file'),
                  makeToolItem(12, 'call-2', 'running', 'Edit file')
                ],
                has_running_step: true,
                has_following_content: false
              }
            ],
            true
          )
        ],
        1,
        [],
        [],
        null,
        [],
        undefined
      );
      expect(store.applyDelta(session, delta2, session.generation)).assertTrue();

      expect(session.turns.length).assertEqual(1);
      expect(session.turns[0] === firstTurnRef).assertTrue();
      expect(session.turns[0].stepsExpanded).assertTrue();
      expect(session.turns[0].liveSegments[0].items.length).assertEqual(2);
      expect(session.turns[0].liveSegments[0].items[0] === firstItemRef).assertTrue();
      expect(session.turns[0].liveSegments[0].items[0].status).assertEqual('completed');
      expect(session.turns[0].liveSegments[0].items[0].detailExpanded).assertTrue();
      expect(session.turns[0].liveSegments[0].items[1].callId).assertEqual('call-2');
    });

    it('segmentKeyStable', 0, () => {
      const store = new OrbitStageStore();
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const delta1 = makeDelta(
        1,
        1,
        false,
        true,
        0,
        [
          makeTurn(
            'turn-0',
            0,
            [
              {
                kind: 'step_group',
                key: 'seg-work-0',
                items: [makeToolItem(11, 'call-1', 'running', 'Step 1')],
                has_running_step: true,
                has_following_content: false
              }
            ],
            true
          )
        ],
        1,
        [],
        [],
        null,
        [],
        undefined
      );
      store.applyDelta(session, delta1, session.generation);

      const firstSegRef = session.turns[0].liveSegments[0];
      const firstKey = firstSegRef.segKey;
      expect(firstKey).assertEqual('seg-work-0');
      firstSegRef.stepsExpanded = true;

      const delta2 = makeDelta(
        2,
        1,
        true,
        false,
        0,
        [
          makeTurn(
            'turn-0',
            0,
            [
              {
                kind: 'step_group',
                key: 'seg-work-0',
                items: [
                  makeToolItem(11, 'call-1', 'completed', 'Step 1'),
                  makeToolItem(12, 'call-2', 'completed', 'Step 2'),
                  makeToolItem(13, 'call-3', 'completed', 'Step 3')
                ],
                has_running_step: false,
                has_following_content: true
              }
            ],
            false
          )
        ],
        1,
        [],
        [],
        null,
        [],
        undefined
      );
      store.applyDelta(session, delta2, session.generation);

      const updatedSeg = session.turns[0].liveSegments[0];
      expect(updatedSeg.segKey).assertEqual(firstKey);
      expect(updatedSeg === firstSegRef).assertTrue();
      expect(updatedSeg.items.length).assertEqual(3);
      expect(updatedSeg.isRunning).assertFalse();
      expect(updatedSeg.hasFollowingContent).assertTrue();
      expect(updatedSeg.stepsExpanded).assertTrue();
    });

    it('draftScopeIsolation', 0, () => {
      const fakeBridge = new FakeDraftBridge();
      const composer = new OrbitComposerStore();
      composer.bindBridge(fakeBridge);
      composer.hydrate(1700000000000);

      composer.setActiveScope('host-a', 'agent-a', 1700000001000);
      composer.setText('Draft for session A');
      composer.setSlashDirective('/plan');

      // Switching to session B must clear active editor state and flush A.
      composer.setActiveScope('host-a', 'agent-b', 1700000002000);
      expect(composer.activeScopeKey).assertEqual('host-a::agent-b');
      expect(composer.text).assertEqual('');
      expect(composer.slashDirective).assertEqual('');

      composer.setText('Draft for session B');

      // New-session draft scope uses draft::<hostId>.
      composer.setActiveScope('host-a', '', 1700000003000);
      expect(composer.activeScopeKey).assertEqual('draft::host-a');
      expect(composer.text).assertEqual('');
      composer.setText('New session draft');

      // Switching back restores exact per-scope drafts without bleeding across sessions.
      composer.setActiveScope('host-a', 'agent-a', 1700000004000);
      expect(composer.text).assertEqual('Draft for session A');
      expect(composer.slashDirective).assertEqual('/plan');

      composer.setActiveScope('host-a', 'agent-b', 1700000005000);
      expect(composer.text).assertEqual('Draft for session B');
      expect(composer.slashDirective).assertEqual('');

      composer.setActiveScope('host-a', '', 1700000006000);
      expect(composer.text).assertEqual('New session draft');

      composer.dispose();
    });

    it('draftSurvivesRestart', 0, () => {
      const fakeBridge = new FakeDraftBridge();
      const nowMs = 1700000010000;

      const store1 = new OrbitComposerStore();
      store1.bindBridge(fakeBridge);
      store1.hydrate(nowMs);
      store1.setActiveScope('host-1', 'agent-42', nowMs);
      store1.setText('Persisted across cold restart');
      store1.setSlashDirective('/review');
      store1.setSideQuestionDraft('Check edge cases');
      expect(store1.flushNow(nowMs + 500)).assertTrue();
      store1.dispose();

      const rawPersisted = fakeBridge.getComposerDraftJson(ORBIT_DRAFTS_STORAGE_KEY);
      expect(rawPersisted !== null).assertTrue();
      const parsed = JSON.parse(rawPersisted as string) as PersistedDraftPayloadV1Dto;
      expect(parsed.version).assertEqual(1);
      expect(parsed.drafts['host-1::agent-42'] !== undefined).assertTrue();

      // Simulate cold restart with brand new OrbitComposerStore over same SQLite backing map.
      const store2 = new OrbitComposerStore();
      store2.bindBridge(fakeBridge);
      store2.hydrate(nowMs + 1000);
      store2.setActiveScope('host-1', 'agent-42', nowMs + 1000);

      expect(store2.text).assertEqual('Persisted across cold restart');
      expect(store2.slashDirective).assertEqual('/review');
      expect(store2.sideQuestionDraft).assertEqual('Check edge cases');

      store2.dispose();
    });

    it('resyncForcesFullRefetch', 0, async (): Promise<void> => {
      const fakeBridge = new FakeStageBridge();
      const stageStore = new OrbitStageStore();
      stageStore.bindBridge(fakeBridge);
      stageStore.setTailLimit(24);
      const session = stageStore.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const handler = new TestEventFlushHandler(stageStore);
      const scheduler = new OrbitEventFrameScheduler(handler);

      // 1. Initial load establishes revision=10.
      expect(await stageStore.fetchIncremental(session, 24)).assertTrue();
      expect(fakeBridge.requests.length).assertEqual(1);
      expect(fakeBridge.requests[0].since_revision).assertEqual(0);
      expect(session.revision).assertEqual(10);

      // 2. fleet_changed MUST NOT trigger any stage delta refetch.
      scheduler.enqueue('{"kind":"fleet_changed","revision":11}');
      scheduler.flushNow();
      expect(handler.fleetDirtyCount).assertEqual(1);
      expect(fakeBridge.requests.length).assertEqual(1);

      // 3. Normal timeline_changed uses incremental since_revision=10.
      scheduler.enqueue('{"kind":"timeline_changed","revision":11,"host_id":"host-1","agent_id":"agent-1"}');
      scheduler.flushNow();
      expect(await handler.pendingFetch).assertTrue();
      expect(fakeBridge.requests.length).assertEqual(2);
      expect(fakeBridge.requests[1].since_revision).assertEqual(10);
      expect(session.revision).assertEqual(11);

      // 4. resync_required forces full refetch with since_revision=0 and bounded turn_limit.
      scheduler.enqueue('{"kind":"resync_required","revision":12}');
      scheduler.flushNow();
      expect(await handler.pendingFetch).assertTrue();
      expect(handler.resyncCallCount).assertEqual(1);
      expect(fakeBridge.requests.length).assertEqual(3);
      expect(fakeBridge.requests[2].since_revision).assertEqual(0);
      expect(fakeBridge.requests[2].since_aux_revision).assertEqual(null);
      expect(fakeBridge.requests[2].turn_limit).assertEqual(24);

      scheduler.dispose();
    });

    it('settledHistoricalTurnNeverActiveThinking', 0, () => {
      const store = new OrbitStageStore();
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const histThinkingItem: TimelineItemDto = {
        item_type: 'assistant_thinking',
        seq: 5,
        item_id: 'think-old',
        text: 'Historical thought from 28 minutes ago'
      };
      const liveThinkingItem: TimelineItemDto = {
        item_type: 'assistant_thinking',
        seq: 20,
        item_id: 'think-live',
        text: 'Currently reasoning'
      };

      const historicalTurn = makeTurn(
        'turn-0',
        0,
        [
          {
            kind: 'step_group',
            key: 'seg-old-0',
            items: [histThinkingItem],
            has_running_step: true,
            has_following_content: false
          }
        ],
        true
      );
      const latestTurn = makeTurn(
        'turn-1',
        1,
        [
          {
            kind: 'step_group',
            key: 'seg-live-1',
            items: [liveThinkingItem],
            has_running_step: true,
            has_following_content: false
          }
        ],
        true
      );

      const delta = makeDelta(
        5,
        1,
        false,
        true,
        0,
        [historicalTurn, latestTurn],
        2,
        [],
        [],
        null,
        [],
        undefined
      );
      expect(store.applyDelta(session, delta, session.generation)).assertTrue();

      // Only the latest turn is active; earlier historical turns must NEVER tick as active thinking.
      expect(session.activeTurnKey).assertEqual('turn-1');
      expect(session.turns[0].displaySegments[0].items[0].isActiveThinking).assertFalse();
      expect(session.turns[1].displaySegments[0].items[0].isActiveThinking).assertTrue();

      // Once the latest turn settles, its thinking item must also stop ticking.
      const settledTurn1 = makeTurn(
        'turn-1',
        1,
        [
          {
            kind: 'step_group',
            key: 'seg-live-1',
            items: [liveThinkingItem],
            has_running_step: false,
            has_following_content: false
          }
        ],
        false
      );
      const deltaSettled = makeDelta(
        6,
        1,
        true,
        false,
        1,
        [settledTurn1],
        2,
        [],
        [],
        null,
        [],
        undefined
      );
      expect(store.applyDelta(session, deltaSettled, session.generation)).assertTrue();
      expect(session.activeTurnKey).assertEqual('');
      expect(session.turns[1].displaySegments[0].items[0].isActiveThinking).assertFalse();
    });

    it('olderHistoryPaginationPreservesWindowAndFlags', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const customBridge = new OlderPaginationTestBridge();

      store.bindBridge(customBridge);
      store.setTailLimit(24);
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      // Case 1: Local-only older window (has_older_history = false, window_start = 1).
      const initLocalOnly: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-1',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [makeTurn('turn-tail-0', 1, [], false)],
        total_turn_count: 2,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 20,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 1,
        has_older_turns: true,
        has_older_history: false,
        oldest_loaded_seq: 10
      };
      expect(store.applyDelta(session, initLocalOnly, session.generation)).assertTrue();
      expect(session.hasOlderTurns).assertTrue();
      expect(session.hasOlderRemoteHistory).assertFalse();
      expect(session.hasOlderHistory).assertTrue();

      const inserted = store.loadOlder(session);
      expect(inserted).assertEqual(1);
      expect(session.windowStartTurnIndex).assertEqual(0);
      expect(session.hasOlderTurns).assertFalse();
      expect(session.hasOlderHistory).assertFalse();
      expect(customBridge.remoteLoadCalls).assertEqual(0);

      // Case 2: Remote older history exists -> loadOlder triggers remote RPC, incremental delta
      // passes turn_limit=null so prepend reset keeps all turns and reuses existing turn models.
      const tailRef = session.turns[1];
      tailRef.stepsExpanded = true;
      session.hasOlderRemoteHistory = true;
      session.hasOlderHistory = true;

      const remoteInserted = store.loadOlder(session);
      expect(remoteInserted).assertEqual(0);
      expect(customBridge.remoteLoadCalls).assertEqual(1);
      expect(session.loadingOlder).assertTrue();

      expect(await store.fetchIncremental(session, 24)).assertTrue();
      expect(customBridge.recordedReqs.length).assertEqual(1);
      expect(customBridge.recordedReqs[0].turn_limit).assertEqual(null);
      expect(session.turns.length).assertEqual(3);
      expect(session.turns[2] === tailRef).assertTrue();
      expect(session.turns[2].stepsExpanded).assertTrue();
      expect(session.loadingOlder).assertFalse();
      expect(session.hasOlderHistory).assertFalse();
    });

    it('olderPrefetchThresholdMatchesSingleScreenBounds', 0, () => {
      // Very dense viewport -> capped at 14 rows (~1 screen).
      expect(computeOlderPrefetchThresholdRows(20, 45)).assertEqual(14);
      // Tall code blocks (3 rows visible) -> floored at 6 rows.
      expect(computeOlderPrefetchThresholdRows(10, 12)).assertEqual(6);
      // Typical 9-row viewport -> exact 1-screen threshold (9 rows).
      expect(computeOlderPrefetchThresholdRows(10, 18)).assertEqual(9);
      // Invalid / uninitialized range -> safe default (8 rows).
      expect(computeOlderPrefetchThresholdRows(10, 5)).assertEqual(8);
    });

    it('prependDeltaPreservesSuffixIdentityWithoutFullReset', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new PrependDeltaTestBridge();
      store.bindBridge(bridge);
      const session = store.activateSession('host-1', 'agent-1') as OrbitStageSession;

      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-1',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-cur-0', 0, [], false),
          makeTurn('turn-cur-1', 1, [], false)
        ],
        total_turn_count: 2,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 40,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 0,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 20
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();
      const preservedBoundaryRow = session.stageRows[0];
      const preservedTailTurn = session.turns[1];
      preservedTailTurn.stepsExpanded = true;
      const preservedTailRow = session.stageRows[session.stageRows.length - 1];

      const localInserted = await store.loadOlderAsync(session);
      expect(localInserted).assertEqual(0);
      expect(bridge.asyncRemoteLoadCalls).assertEqual(1);
      expect(session.loadingOlder).assertTrue();

      expect(await store.fetchIncremental(session, 24)).assertTrue();
      expect(bridge.fullDeltaCalls).assertEqual(0);
      expect(bridge.recordedPrependReqs.length).assertEqual(1);
      expect(bridge.recordedPrependReqs[0].known_first_turn_key).assertEqual('turn-cur-0');
      expect(bridge.recordedPrependReqs[0].known_second_turn_key).assertEqual('turn-cur-1');
      expect(session.turns.length).assertEqual(4);
      expect(session.turns[0].turnKey).assertEqual('turn-old-0');
      expect(session.turns[1].turnKey).assertEqual('turn-old-1');
      expect(session.turns[3] === preservedTailTurn).assertTrue();
      expect(session.turns[3].stepsExpanded).assertTrue();
      expect(session.turns[3].plainTurnIndex).assertEqual(3);
      // Common-suffix matching keeps the boundary turn's existing OrbitStageRow object intact
      // (pure head splice, zero deletion of visible boundary rows!).
      expect(session.stageRows.indexOf(preservedBoundaryRow) > 0).assertTrue();
      expect(session.stageRows[session.stageRows.length - 1] === preservedTailRow).assertTrue();
      expect(session.loadingOlder).assertFalse();
      expect(session.hasOlderHistory).assertFalse();
    });

    it('stageRowsDataSourceEmitsAddAtZeroOnHeadPrependWithoutReload', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new PrependDeltaTestBridge();
      store.bindBridge(bridge);
      const session = store.activateSession('host-ds', 'agent-ds') as OrbitStageSession;

      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-ds',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-cur-0', 0, [], false),
          makeTurn('turn-cur-1', 1, [], false)
        ],
        total_turn_count: 2,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 40,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 0,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 20
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();

      const recordedOps: DataOperation[] = [];
      const listener: DataChangeListener = {
        onDataReloaded: (): void => {},
        onDataAdded: (_index: number): void => {},
        onDataAdd: (_index: number): void => {},
        onDataMoved: (_from: number, _to: number): void => {},
        onDataMove: (_from: number, _to: number): void => {},
        onDataDeleted: (_index: number): void => {},
        onDataDelete: (_index: number): void => {},
        onDataChanged: (_index: number): void => {},
        onDataChange: (_index: number): void => {},
        onDatasetChange: (ops: DataOperation[]): void => {
          for (let i = 0; i < ops.length; i++) {
            recordedOps.push(ops[i]);
          }
        }
      };
      session.stageRowsDataSource.registerDataChangeListener(listener);
      try {
        await store.loadOlderAsync(session);
        expect(await store.fetchIncremental(session, 24)).assertTrue();
        expect(recordedOps.length > 0).assertTrue();
        let sawHeadAdd = false;
        let sawReload = false;
        let sawDelete = false;
        for (let i = 0; i < recordedOps.length; i++) {
          const op = recordedOps[i];
          if (op.type === DataOperationType.ADD) {
            const addOp = op as DataAddOperation;
            if (addOp.index === 0 && (addOp.count ?? 1) > 0) {
              sawHeadAdd = true;
            }
          } else if (op.type === DataOperationType.RELOAD) {
            sawReload = true;
          } else if (op.type === DataOperationType.DELETE) {
            sawDelete = true;
          }
        }
        expect(sawHeadAdd).assertTrue();
        expect(sawReload).assertFalse();
        expect(sawDelete).assertFalse();
      } finally {
        session.stageRowsDataSource.unregisterDataChangeListener(listener);
      }
    });

    it('composerStoreApplyRemoteClearEmptiesActiveAndBackgroundScopes', 0, () => {
      const composer = new OrbitComposerStore();
      const activeKey = composerDraftScopeKey('host-1', 'ag-active');
      const bgKey = composerDraftScopeKey('host-1', 'ag-bg');
      composer.setActiveScope('host-1', 'ag-active');

      composer.applyRemoteTextForScope(activeKey, 'hello from desktop');
      composer.applyRemoteTextForScope(bgKey, 'background draft');
      expect(composer.text).assertEqual('hello from desktop');
      expect(composer.getDraftForScope(bgKey)?.text ?? '').assertEqual('background draft');

      // One-shot delete or remote send submits an empty string clear -> both scopes must clear
      composer.applyRemoteTextForScope(activeKey, '');
      composer.applyRemoteTextForScope(bgKey, '');
      expect(composer.text).assertEqual('');
      expect(composer.getDraftForScope(bgKey)?.text ?? '').assertEqual('');
    });

    it('liveIncrementalFetchWithOlderHistoryUsesDeltaNotPrependWhenNotLoadingOlder', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new PrependDeltaTestBridge();
      store.bindBridge(bridge);
      const session = store.activateSession('host-live', 'agent-live') as OrbitStageSession;

      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-live',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-cur-0', 0, [], false),
          makeTurn('turn-cur-1', 1, [], false)
        ],
        total_turn_count: 2,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 40,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 0,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 20
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();
      expect(session.hasOlderRemoteHistory).assertTrue();
      expect(session.loadingOlder).assertFalse();

      expect(await store.fetchIncremental(session, 24)).assertTrue();
      expect(bridge.recordedPrependReqs.length).assertEqual(0);
      expect(bridge.fullDeltaCalls).assertEqual(1);
    });

    it('concurrentStreamingDeltaDuringLocalOlderSliceNeverResetsOrDuplicatesTurns', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new ConcurrentSliceAndStreamBridge();
      store.bindBridge(bridge);
      const session = store.activateSession('host-race', 'agent-race') as OrbitStageSession;

      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-race',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-10', 10, [], false),
          makeTurn('turn-11', 11, [], true)
        ],
        total_turn_count: 12,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 110,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 10,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 10
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();
      expect(session.windowStartTurnIndex).assertEqual(10);

      // 1. Start async local older slice (`windowStartTurnIndex = 10 -> start = 2, count = 8`).
      const loadPromise = store.loadOlderAsync(session);
      expect(session.loadingOlder).assertTrue();
      expect(session.loadingRemoteOlder).assertFalse();
      expect(bridge.sliceCalls).assertEqual(1);

      // 2. While slice is awaiting, a live streaming tail delta arrives.
      expect(await store.fetchIncremental(session, 24)).assertTrue();
      expect(bridge.deltaReqs.length).assertEqual(1);
      // MUST remain strictly windowed (`turn_limit !== null` and `since_window_start_turn_index === 10`),
      // NEVER flipping `preserveFullLoadedHistory = true` and causing a full reset or gap recovery!
      expect(bridge.deltaReqs[0].turn_limit !== null).assertTrue();
      expect(bridge.deltaReqs[0].since_window_start_turn_index).assertEqual(10);
      expect(session.loadingOlder).assertTrue();

      // 3. Resolve the local older slice with turns 2..9 (plus an intentional duplicate `turn-10` to test dedup).
      const slicePayload: StageTurnDto[] = [
        makeTurn('turn-2', 2, [], false),
        makeTurn('turn-3', 3, [], false),
        makeTurn('turn-10', 10, [], false)
      ];
      if (bridge.sliceResolver !== null) {
        bridge.sliceResolver(JSON.stringify(slicePayload));
      }
      const inserted = await loadPromise;
      expect(inserted).assertEqual(2);
      expect(session.windowStartTurnIndex).assertEqual(2);
      expect(session.loadingOlder).assertFalse();
      expect(session.turns.length).assertEqual(4);
      expect(session.turns[0].turnKey).assertEqual('turn-2');
      expect(session.turns[1].turnKey).assertEqual('turn-3');
      expect(session.turns[2].turnKey).assertEqual('turn-10');
      expect(session.turns[3].turnKey).assertEqual('turn-11');
      expect(session.lastRowSyncKind).assertEqual('pure_head_prepend');

      // Every flattened stageRow composite key must be strictly unique.
      const seen = new Set<string>();
      for (let i = 0; i < session.stageRows.length; i++) {
        const k = `${session.stageRows[i].rowKey}#${session.stageRows[i].kind}`;
        expect(seen.has(k)).assertFalse();
        seen.add(k);
      }
    });

    it('staleLocalSliceAfterWindowResetIsDroppedWithoutCorruptingTurns', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new ConcurrentSliceAndStreamBridge();
      store.bindBridge(bridge);
      const session = store.activateSession('host-stale', 'agent-stale') as OrbitStageSession;

      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-stale',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-10', 10, [], false),
          makeTurn('turn-11', 11, [], false)
        ],
        total_turn_count: 12,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 110,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 10,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 10
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();

      const loadPromise = store.loadOlderAsync(session);
      // Simulate an out-of-band reset that already expanded `windowStartTurnIndex` to 0.
      const resetDelta: AgentStageDeltaDto = {
        revision: 2,
        host_id: 'host-stale',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-2', 2, [], false),
          makeTurn('turn-10', 10, [], false),
          makeTurn('turn-11', 11, [], false)
        ],
        total_turn_count: 3,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 120,
        reset: true,
        aux_revision: 1,
        aux_unchanged: true,
        window_start_turn_index: 0,
        has_older_turns: false,
        has_older_history: false,
        oldest_loaded_seq: 1
      };
      expect(store.applyDelta(session, resetDelta, session.generation)).assertTrue();

      if (bridge.sliceResolver !== null) {
        bridge.sliceResolver(JSON.stringify([makeTurn('turn-2', 2, [], false)]));
      }
      const inserted = await loadPromise;
      expect(inserted).assertEqual(0);
      expect(session.windowStartTurnIndex).assertEqual(0);
      expect(session.turns.length).assertEqual(3);
    });

    it('activeScrollDeferralCoalescesTailDeltasAndFlushesOnStopWithoutBlockingRemoteOlder', 0, async (): Promise<void> => {
      const store = new OrbitStageStore();
      const bridge = new PrependDeltaTestBridge();
      store.bindBridge(bridge);
      let scheduledCount = 0;
      store.setRefetchScheduler((_h: string, _a: string, _limit: number): void => {
        scheduledCount += 1;
      });
      const session = store.activateSession('host-scroll', 'agent-scroll') as OrbitStageSession;
      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'host-scroll',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [
          makeTurn('turn-cur-0', 0, [], false),
          makeTurn('turn-cur-1', 1, [], true)
        ],
        total_turn_count: 2,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 40,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 0,
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: 20
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();

      // While actively scrolling away from bottom, non-urgent tail incremental fetch is deferred.
      store.setActiveScrollDeferral(session.key, true);
      expect(await store.fetchIncremental(session, 24)).assertFalse();
      expect(bridge.fullDeltaCalls).assertEqual(0);

      // Remote older load (`loadingRemoteOlder === true`) MUST bypass scroll deferral immediately!
      await store.loadOlderAsync(session);
      expect(session.loadingRemoteOlder).assertTrue();
      expect(await store.fetchIncremental(session, 24)).assertTrue();
      expect(bridge.recordedPrependReqs.length).assertEqual(1);

      // Stopping scroll flushes any pending deferred tail fetch cleanly.
      store.setActiveScrollDeferral(session.key, false);
      expect(scheduledCount >= 1).assertTrue();
      store.dispose();
    });

    it('ensureStageRowListUniqueKeysDisambiguatesCollidingCompositeKeys', 0, () => {
      const turn = new OrbitStageTurnModel(makeTurn('turn-dup', 0, [], false), false);
      const r1 = new OrbitStageRow('msg:shared:p#0', 'md_plain', turn);
      const r2 = new OrbitStageRow('msg:shared:p#0', 'md_plain', turn);
      const r3 = new OrbitStageRow('msg:existing:p#0', 'md_plain', turn);
      const rows: OrbitStageRow[] = [r1, r2, r3];
      const reserved: Set<string> = new Set<string>(['msg:existing:p#0#md_plain']);
      const fixed = ensureStageRowListUniqueKeys(rows, reserved);
      expect(fixed).assertEqual(2);
      expect(rows[0].rowKey).assertEqual('msg:shared:p#0');
      expect(rows[1].rowKey).assertEqual('msg:shared:p#0~d2');
      expect(rows[2].rowKey).assertEqual('msg:existing:p#0~d2');
    });

    it('applyPrependDeltaRekeysBoundaryHeadTurnInPlacePreservingRowAndBlockIdentity', 0, () => {
      const store = new OrbitStageStore();
      const session = store.getOrCreateSession('h1', 'a1');
      const replyItem: TimelineItemDto = {
        item_type: 'assistant_message',
        seq: 20,
        item_id: 'msg-20',
        text: 'Boundary reply',
        streaming: false,
        blocks: [{
          kind: 'paragraph',
          content_hash: 'h-para-20',
          spans: [{
            text: 'Boundary reply',
            bold: false,
            italic: false,
            strikethrough: false,
            inline_code: false,
            link_url: null
          }]
        }]
      };
      const stepItem: TimelineItemDto = {
        item_type: 'tool_call',
        seq: 19,
        call_id: 'call-19',
        status: 'completed',
        title: 'Ran build'
      };
      const partialHeadTurn: StageTurnDto = {
        key: 'turn-init-19',
        turn_index: 0,
        anchor_seq: 19,
        user_prompt: null,
        is_compaction_command: false,
        folded_steps: [stepItem],
        work_counts: emptyWorkCounts(),
        work_summary_label: 'Ran 1 command',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: 1200,
        terminal_reply: replyItem,
        notices: [],
        live_segments: [
          {
            key: 'seg-19',
            kind: 'step_group',
            items: [stepItem],
            summary: {
              counts: {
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
              },
              label: 'Ran 1 command',
              live_label: '',
              label_includes_failure: false
            }
          },
          {
            key: 'seg-20',
            kind: 'assistant_message',
            item: replyItem
          }
        ],
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1000,
        completed_at_ms: 2200
      };
      const initDelta: AgentStageDeltaDto = {
        revision: 1,
        host_id: 'h1',
        agent: null,
        replace_from_turn_index: 0,
        changed_turns: [partialHeadTurn],
        total_turn_count: 1,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        latest_seq: 20,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
        window_start_turn_index: 0,
        has_older_turns: false,
        has_older_history: true,
        oldest_loaded_seq: 19
      };
      expect(store.applyDelta(session, initDelta, session.generation)).assertTrue();
      expect(session.hasStageRows).assertTrue();
      const origTurnModel = session.turns[0];
      origTurnModel.userStepsExpandState = 1;
      const origWorkedRow = session.stageRows[0];
      const origReplyRow = session.stageRows[1];
      const origBlockRef = origReplyRow.block;
      expect(origWorkedRow.rowKey).assertEqual('worked:assistant_message:msg-20');

      const promptItem: TimelineItemDto = {
        item_type: 'user_prompt',
        seq: 18,
        item_id: 'prompt-18',
        text: 'Run the build'
      };
      const mergedHeadTurn: StageTurnDto = {
        key: 'turn-18',
        turn_index: 0,
        anchor_seq: 18,
        user_prompt: promptItem,
        is_compaction_command: false,
        folded_steps: [stepItem],
        work_counts: emptyWorkCounts(),
        work_summary_label: 'Ran 1 command',
        work_summary_live_label: '',
        work_summary_includes_failure: false,
        thought_duration_ms: null,
        turn_duration_ms: 1200,
        terminal_reply: replyItem,
        notices: [],
        live_segments: partialHeadTurn.live_segments,
        turn_diffs: [],
        has_error: false,
        has_unrecovered_error: false,
        has_active_item: false,
        started_at_ms: 1000,
        completed_at_ms: 2200
      };
      const prependDelta: AgentStagePrependDeltaDto = {
        revision: 2,
        host_id: 'h1',
        agent: null,
        fallback_full: false,
        replace_head_count: 1,
        prepended_turns: [mergedHeadTurn],
        tail_replace_from_turn_index: 1,
        tail_changed_turns: [],
        total_turn_count: 1,
        window_start_turn_index: 0,
        has_older_turns: false,
        has_older_history: false,
        oldest_loaded_seq: 18,
        latest_seq: 20,
        aux_revision: 1,
        aux_unchanged: true,
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        active_turn_key: null
      };
      expect(store.applyPrependDelta(session, prependDelta, session.generation, true)).assertTrue();
      // Exact turn/block/row identities and user disclosure state survive boundary re-keying,
      // and anchoring `worked:<itemKey>` yields a pure head ADD (`pure_head_prepend`)!
      expect(session.turns[0] === origTurnModel).assertTrue();
      expect(session.turns[0].turnKey).assertEqual('turn-18');
      expect(session.turns[0].userStepsExpandState).assertEqual(1);
      expect(session.lastRowSyncKind).assertEqual('pure_head_prepend');
      expect(session.lastHeadPrependInsertedRows).assertEqual(1);
      expect(session.stageRows[0].kind).assertEqual('user_prompt');
      expect(session.stageRows[1] === origWorkedRow).assertTrue();
      expect(session.stageRows[2] === origReplyRow).assertTrue();
      expect(session.stageRows[2].block === origBlockRef).assertTrue();

      session.clearTurnsAndIndex();
      expect(session.hasStageRows).assertFalse();
      store.dispose();
    });

    it('stageRowPrecomputesStepGroupMetadataAndRoutesReuseIdsInO1', 0, () => {
      const emptyThought: TimelineItemDto = {
        item_type: 'assistant_thinking',
        seq: 1,
        item_id: 'th-1',
        text: '   '
      };
      const richThought: TimelineItemDto = {
        item_type: 'assistant_thinking',
        seq: 2,
        item_id: 'th-2',
        text: 'Analyzing layout cost'
      };
      const failedTool: TimelineItemDto = {
        item_type: 'tool_call',
        seq: 3,
        call_id: 'call-fail',
        status: 'failed',
        title: 'cargo test'
      };
      const turnDto: StageTurnDto = {
        key: 'turn-meta-check',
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
        live_segments: [
          {
            key: 'seg-static',
            kind: 'step_group',
            items: [emptyThought],
            has_following_content: true
          },
          {
            key: 'seg-thought',
            kind: 'step_group',
            items: [richThought],
            has_following_content: true
          },
          {
            key: 'seg-failed',
            kind: 'step_group',
            items: [failedTool],
            has_following_content: false
          }
        ],
        turn_diffs: [],
        has_error: true,
        has_unrecovered_error: true,
        has_active_item: false,
        started_at_ms: 1000,
        completed_at_ms: 2000
      };
      const turn = new OrbitStageTurnModel(turnDto, false);
      const rows = projectTurnToStageRows(turn, {
        turnListIndex: 0,
        isTurnActive: false,
        isLastTurn: true,
        canForkSession: true,
        loadingOlderAtTop: false
      });
      expect(rows.length >= 3).assertTrue();
      // Empty single-thought group cannot expand -> static reuse pool
      expect(rows[0].stepIsThoughtOnly).assertTrue();
      expect(rows[0].stepCanExpandCollapsed).assertFalse();
      expect(resolveStepGroupReuseId(rows[0])).assertEqual('step_group:static');

      // Populated thought-only group collapsed by default -> collapsed reuse pool
      expect(rows[1].stepIsThoughtOnly).assertTrue();
      expect(rows[1].stepCanExpandCollapsed).assertTrue();
      expect(resolveStepGroupReuseId(rows[1])).assertEqual('step_group:collapsed');
      if (rows[1].segment !== null) {
        rows[1].segment.userStepsExpandState = 1;
      }
      expect(resolveStepGroupReuseId(rows[1])).assertEqual('step_group:expanded_thought');

      // Trailing unrecovered failure auto-opens -> expanded_list pool
      expect(rows[2].stepHasUnrecoveredFailure).assertTrue();
      expect(rows[2].stepAutoOpenForError).assertTrue();
      expect(resolveStepGroupReuseId(rows[2])).assertEqual('step_group:expanded_list');

      // Active step group routes to dedicated `step_group:active` pool
      rows[2].stepIsActive = true;
      expect(resolveStepGroupReuseId(rows[2])).assertEqual('step_group:active');
    });

    it('timelineItemSettledFastPathSkipsUnchangedAndAppliesMutations', 0, () => {
      const settledToolDto: TimelineItemDto = {
        item_type: 'tool_call',
        seq: 10,
        call_id: 'call-10',
        status: 'completed',
        title: 'Edit file',
        text: 'done',
        diff_files: [{
          path: 'src/a.ets',
          additions: 2,
          deletions: 1,
          lines: [{ kind: 'added', old_line: null, new_line: 1, content: 'const x = 1;' }]
        }]
      };
      const item = new OrbitTimelineItemModel(settledToolDto);
      expect(item.patchFromDto(settledToolDto)).assertFalse();
      expect(item.lastPatchMetaChanged).assertFalse();

      // Mutating status or diff_files must bypass fast path and apply cleanly
      const updatedToolDto: TimelineItemDto = {
        item_type: 'tool_call',
        seq: 10,
        call_id: 'call-10',
        status: 'failed',
        title: 'Edit file',
        text: 'failed',
        diff_files: [{
          path: 'src/a.ets',
          additions: 3,
          deletions: 1,
          lines: [
            { kind: 'added', old_line: null, new_line: 1, content: 'const x = 1;' },
            { kind: 'added', old_line: null, new_line: 2, content: 'const y = 2;' }
          ]
        }]
      };
      expect(item.patchFromDto(updatedToolDto)).assertTrue();
      expect(item.status).assertEqual('failed');
      expect(item.diffFiles[0].additions).assertEqual(3);
    });
  });
}
