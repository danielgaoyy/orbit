/**
 * Scoped Git Review, Diff-Mode Tracker State Machine, Collab Status, and Write Actions.
 *
 * Extracted from `OrbitHarmonyStore.ets`. Preserves all visibility-scoped tracker invariants
 * (R5-P1-1, R17..R24) and parallelizes `loadScopedGitCollabStatus` via `Promise.all`.
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import { orbitLogWarn } from '../OrbitLogger';
import {
  clipCodeForSyncHighlightPreview,
  cwdPathsEquivalent,
  GitCommitResultDto,
  GitConflictEntryDto,
  GitCreatePrResultDto,
  GitDiscardFilesRequestDto,
  GitGeneratedCommitMessageDto,
  GitPrStatusDto,
  GitPushRequestDto,
  GitPushResultDto,
  GitRebaseStatusDto,
  GitReviewDto,
  GitStashEntryDto,
  GitStatusSnapshotDto,
  gitStatusMayHaveDiffForSlot,
  HighlightedCodeDto,
  HighlightWorkspaceCodeRequestDto,
  nonBlankPath,
  normalizeAbsoluteCwd,
  OrbitScopedActionOutcome
} from '../OrbitTypes';
import { encodeSidePanelKeyTuple, OrbitSidePanelStore } from './OrbitSidePanelStore';
import {
  ORBIT_MAX_GIT_DIFF_TRACKERS,
  OrbitGitDiffModeState,
  OrbitGitDiffModeTracker,
  OrbitScopedGitCollabData
} from './OrbitStoreContracts';

export interface OrbitGitReviewHost {
  getBridge(): OrbitCoreBridge | null;
  getSelectedHostId(): string;
  getActiveCwd(): string;
  isSidePanelActuallyVisible(): boolean;
  getSidePanelStore(): OrbitSidePanelStore;
  bumpPanelDataRevision(): void;
  onGitPanelRevisionBumped(rev: number): void;
  onGitStatusSynced(status: GitStatusSnapshotDto | null): void;
  showToast(message: string, isError: boolean): void;
  showToastResource(res: Resource, isError: boolean, detail?: string): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
}

@ObservedV2
export class OrbitGitReviewStore {
  @Trace public gitPanelRevision: number = 0;
  @Trace public gitStatus: GitStatusSnapshotDto | null = null;

  private readonly gitDiffModeTrackers: Map<string, OrbitGitDiffModeTracker> =
    new Map<string, OrbitGitDiffModeTracker>();
  private gitDiffTrackerClock: number = 0;
  private readonly host: OrbitGitReviewHost;

  constructor(host: OrbitGitReviewHost) {
    this.host = host;
  }

  private bumpGitPanelRev(): void {
    this.gitPanelRevision += 1;
    this.host.onGitPanelRevisionBumped(this.gitPanelRevision);
  }

  public get gitDiffTrackerCount(): number {
    return this.gitDiffModeTrackers.size;
  }

  public dispose(): void {
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      this.clearGitDiffSettleTimer(tracker);
      tracker.cachedSnapshot = null;
      tracker.lastStatus = null;
    });
    this.gitDiffModeTrackers.clear();
  }

  public evictHost(hostId: string): void {
    this.releaseGitDiffTrackersForHost(hostId);
  }

  public onMemoryPressure(): void {
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (!this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        tracker.cachedSnapshot = null;
      }
    });
  }

  private normalizeGitRelPath(raw: string): string {
    if (raw.length === 0) {
      return '';
    }
    if (raw.startsWith('/')) {
      return raw;
    }
    const segs = raw.split('/');
    const out: string[] = [];
    for (let i = 0; i < segs.length; i += 1) {
      const s = segs[i];
      if (s.length === 0 || s === '.') {
        continue;
      }
      out.push(s);
    }
    return out.join('/');
  }

  public normalizeGitFocusPath(focusPath: string | null): string | null {
    if (focusPath === null) {
      return null;
    }
    const norm = this.normalizeGitRelPath(focusPath);
    return norm.length > 0 ? norm : null;
  }

  private safeReadGitReviewSnapshot(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): GitReviewDto | null {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return null;
    }
    try {
      const normPath = this.normalizeGitFocusPath(focusPath);
      const raw = bridge.gitReviewJson(hostId, cwd, normPath, staged);
      if (raw === undefined || raw === null || raw.trim().length === 0) {
        return null;
      }
      return JSON.parse(raw) as GitReviewDto | null;
    } catch (_err) {
      return null;
    }
  }

  private clearGitDiffSettleTimer(tracker: OrbitGitDiffModeTracker): void {
    if (tracker.settleTimerId !== -1) {
      clearTimeout(tracker.settleTimerId);
      tracker.settleTimerId = -1;
    }
  }

  private gitDiffTrackerKey(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): string {
    const normPath = this.normalizeGitFocusPath(focusPath);
    return encodeSidePanelKeyTuple([
      'git_diff_mode',
      hostId.trim(),
      normalizeAbsoluteCwd(cwd),
      normPath === null ? 'all:' : `file:${normPath}`,
      staged ? 'S' : 'U'
    ]);
  }

  private isTrackerCurrentlyVisibleReviewTab(tracker: OrbitGitDiffModeTracker): boolean {
    if (!this.host.isSidePanelActuallyVisible()) {
      return false;
    }
    const activeTab = this.host.getSidePanelStore().activeTab;
    if (activeTab === null || activeTab.kind !== 'review') {
      return false;
    }
    if (activeTab.hostId.trim() !== tracker.hostId) {
      return false;
    }
    const tabCwd = nonBlankPath(activeTab.cwd);
    if (tabCwd.length === 0 || normalizeAbsoluteCwd(tabCwd) !== tracker.normCwd) {
      return false;
    }
    if ((activeTab.gitStaged === true) !== tracker.staged) {
      return false;
    }
    return this.normalizeGitFocusPath(activeTab.path) === tracker.focusPath;
  }

  private evictInactiveGitDiffTrackersIfNeeded(keepKey: string): void {
    if (this.gitDiffModeTrackers.size <= ORBIT_MAX_GIT_DIFF_TRACKERS) {
      return;
    }
    while (this.gitDiffModeTrackers.size > ORBIT_MAX_GIT_DIFF_TRACKERS) {
      let oldestIdleKey = '';
      let oldestIdleClock = Number.MAX_SAFE_INTEGER;
      let oldestAnyInactiveKey = '';
      let oldestAnyInactiveClock = Number.MAX_SAFE_INTEGER;
      this.gitDiffModeTrackers.forEach((tr: OrbitGitDiffModeTracker, key: string): void => {
        if (key === keepKey || this.isTrackerCurrentlyVisibleReviewTab(tr)) {
          return;
        }
        if (tr.modeState !== 'loading' && tr.lastTouchedAt < oldestIdleClock) {
          oldestIdleClock = tr.lastTouchedAt;
          oldestIdleKey = key;
        }
        if (tr.lastTouchedAt < oldestAnyInactiveClock) {
          oldestAnyInactiveClock = tr.lastTouchedAt;
          oldestAnyInactiveKey = key;
        }
      });
      const victimKey = oldestIdleKey.length > 0 ? oldestIdleKey : oldestAnyInactiveKey;
      if (victimKey.length === 0) {
        break;
      }
      const victim = this.gitDiffModeTrackers.get(victimKey);
      if (victim !== undefined) {
        this.clearGitDiffSettleTimer(victim);
        victim.cachedSnapshot = null;
        victim.lastStatus = null;
      }
      this.gitDiffModeTrackers.delete(victimKey);
    }
  }

  public releaseGitDiffTrackerIfUnused(
    hostId: string,
    cwd: string | null,
    focusPath: string | null
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    const modes: boolean[] = [false, true];
    for (let i = 0; i < modes.length; i += 1) {
      const key = this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, modes[i]);
      const tracker = this.gitDiffModeTrackers.get(key);
      if (tracker === undefined || this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        continue;
      }
      this.clearGitDiffSettleTimer(tracker);
      tracker.cachedSnapshot = null;
      tracker.lastStatus = null;
      this.gitDiffModeTrackers.delete(key);
    }
  }

  public releaseGitDiffTrackersForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const toDelete: string[] = [];
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker, key: string): void => {
      if (tracker.hostId === cleanHost) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.cachedSnapshot = null;
        tracker.lastStatus = null;
        toDelete.push(key);
      }
    });
    for (let i = 0; i < toDelete.length; i += 1) {
      this.gitDiffModeTrackers.delete(toDelete[i]);
    }
  }

  public hasCachedGitDiffPayload(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged?: boolean
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    if (staged !== undefined) {
      const tracker = this.gitDiffModeTrackers.get(
        this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
      );
      return tracker !== undefined && tracker.cachedSnapshot !== null;
    }
    const uTracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, false)
    );
    const sTracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, true)
    );
    return (
      (uTracker !== undefined && uTracker.cachedSnapshot !== null) ||
      (sTracker !== undefined && sTracker.cachedSnapshot !== null)
    );
  }

  public markHiddenGitTrackersDirty(hostId: string, cwd: string): void {
    const cleanHost = hostId.trim();
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (cleanHost.length === 0 || normCwd.length === 0) {
      return;
    }
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (tracker.hostId !== cleanHost || tracker.normCwd !== normCwd) {
        return;
      }
      tracker.dirtyWhileHidden = true;
      tracker.cachedSnapshot = null;
    });
  }

  private getOrCreateGitDiffTracker(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): OrbitGitDiffModeTracker {
    const key = this.gitDiffTrackerKey(hostId, cwd, focusPath, staged);
    this.gitDiffTrackerClock += 1;
    const existing = this.gitDiffModeTrackers.get(key);
    if (existing !== undefined) {
      existing.rawCwd = nonBlankPath(cwd);
      existing.lastTouchedAt = this.gitDiffTrackerClock;
      return existing;
    }
    const created: OrbitGitDiffModeTracker = {
      hostId: hostId.trim(),
      normCwd: normalizeAbsoluteCwd(cwd),
      rawCwd: nonBlankPath(cwd),
      focusPath: this.normalizeGitFocusPath(focusPath),
      staged: staged,
      requestSeq: 0,
      modeState: 'idle',
      baselineDiffRevision: 0,
      confirmedDiffRevision: 0,
      dirtyWhileHidden: false,
      lastStatus: null,
      cachedSnapshot: null,
      settleTimerId: -1,
      lastTouchedAt: this.gitDiffTrackerClock,
      nonErrorLoadingRecoveryBudget: 1,
      lastObservedIdentityEpoch: 0,
      lastObservedStatusRevision: 0,
      lastHandledErrorRevision: 0,
      pendingErrorRecovery: false,
      errorObservedStatusRevision: 0
    };
    this.gitDiffModeTrackers.set(key, created);
    this.evictInactiveGitDiffTrackersIfNeeded(key);
    return created;
  }

  private readSnapStatusRevision(snap: GitReviewDto | null): number {
    return snap !== null && typeof snap.status_revision === 'number' && snap.status_revision > 0
      ? snap.status_revision
      : 0;
  }

  private readSnapIdentityEpoch(snap: GitReviewDto | null): number {
    return snap !== null && typeof snap.cwd_identity_epoch === 'number' && snap.cwd_identity_epoch > 0
      ? snap.cwd_identity_epoch
      : 0;
  }

  private readSnapStatusIdentityEpoch(snap: GitReviewDto | null): number {
    if (snap === null || snap.status === null || snap.status === undefined) {
      return -1;
    }
    if (typeof snap.status_identity_epoch === 'number') {
      return snap.status_identity_epoch;
    }
    return this.readSnapIdentityEpoch(snap);
  }

  private readSnapDiffErrorRevision(snap: GitReviewDto | null): number {
    return snap !== null &&
      typeof snap.last_diff_error_revision === 'number' &&
      snap.last_diff_error_revision > 0
      ? snap.last_diff_error_revision
      : 0;
  }

  private readSnapDiffErrorStatusRevision(snap: GitReviewDto | null, fallbackStatusRev: number): number {
    if (snap !== null && typeof snap.last_diff_error_status_revision === 'number') {
      return snap.last_diff_error_status_revision;
    }
    return fallbackStatusRev;
  }

  public requestScopedGitReviewFetch(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    includeStatus: boolean = true,
    preloadedSnap: GitReviewDto | null = null,
    resetRetryBudget: boolean = true
  ): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    this.clearGitDiffSettleTimer(tracker);

    const preSnap =
      preloadedSnap !== null
        ? preloadedSnap
        : this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    const preDiffRev =
      preSnap !== null && typeof preSnap.diff_revision === 'number' && preSnap.diff_revision > 0
        ? preSnap.diff_revision
        : 0;
    if (preSnap !== null) {
      if (preSnap.status !== undefined) {
        tracker.lastStatus = preSnap.status;
      }
      const preEpoch = this.readSnapIdentityEpoch(preSnap);
      const preStatusEpoch = this.readSnapStatusIdentityEpoch(preSnap);
      if (preEpoch > tracker.lastObservedIdentityEpoch && preStatusEpoch === preEpoch) {
        tracker.lastObservedIdentityEpoch = preEpoch;
      }
      const preStatusRev = this.readSnapStatusRevision(preSnap);
      if (preStatusEpoch === preEpoch && preStatusRev > tracker.lastObservedStatusRevision) {
        tracker.lastObservedStatusRevision = preStatusRev;
      }
      const preErrRev = this.readSnapDiffErrorRevision(preSnap);
      if (preErrRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = preErrRev;
      }
    }

    tracker.dirtyWhileHidden = false;
    tracker.cachedSnapshot = null;
    tracker.pendingErrorRecovery = false;
    if (resetRetryBudget) {
      tracker.nonErrorLoadingRecoveryBudget = 1;
    }
    tracker.requestSeq += 1;
    const reqSeq = tracker.requestSeq;
    tracker.modeState = 'loading';
    tracker.baselineDiffRevision = preDiffRev;

    tracker.settleTimerId = setTimeout((): void => {
      if (tracker.requestSeq === reqSeq && tracker.modeState === 'loading') {
        tracker.settleTimerId = -1;
        tracker.modeState = 'unverified';
        tracker.cachedSnapshot = null;
        this.bumpGitPanelRev();
        this.host.bumpPanelDataRevision();
      }
    }, 1500);

    try {
      if (includeStatus) {
        bridge.fetchGitStatus(cleanHost, cleanCwd);
      }
      bridge.fetchGitDiff(cleanHost, cleanCwd, tracker.focusPath, staged);
    } catch (err) {
      this.clearGitDiffSettleTimer(tracker);
      tracker.modeState = 'unverified';
      tracker.cachedSnapshot = null;
      orbitLogWarn('OrbitStore', 'fetchScopedGitReview failed', err as Object);
    }
  }

  private adoptInFlightGitReviewFetch(
    tracker: OrbitGitDiffModeTracker,
    snap: GitReviewDto
  ): void {
    this.clearGitDiffSettleTimer(tracker);
    if (snap.status !== undefined) {
      tracker.lastStatus = snap.status;
    }
    const snapEpoch = this.readSnapIdentityEpoch(snap);
    const snapStatusEpoch = this.readSnapStatusIdentityEpoch(snap);
    if (snapEpoch > tracker.lastObservedIdentityEpoch && snapStatusEpoch === snapEpoch) {
      tracker.lastObservedIdentityEpoch = snapEpoch;
    }
    const snapStatusRev = this.readSnapStatusRevision(snap);
    if (snapStatusEpoch === snapEpoch && snapStatusRev > tracker.lastObservedStatusRevision) {
      tracker.lastObservedStatusRevision = snapStatusRev;
    }
    const snapErrRev = this.readSnapDiffErrorRevision(snap);
    if (snapErrRev > tracker.lastHandledErrorRevision) {
      tracker.lastHandledErrorRevision = snapErrRev;
    }
    tracker.dirtyWhileHidden = false;
    tracker.cachedSnapshot = null;
    tracker.confirmedDiffRevision = 0;
    tracker.baselineDiffRevision = 0;
    tracker.pendingErrorRecovery = false;
    tracker.requestSeq += 1;
    const reqSeq = tracker.requestSeq;
    tracker.modeState = 'loading';
    tracker.settleTimerId = setTimeout((): void => {
      if (tracker.requestSeq === reqSeq && tracker.modeState === 'loading') {
        tracker.settleTimerId = -1;
        tracker.modeState = 'unverified';
        tracker.cachedSnapshot = null;
        this.bumpGitPanelRev();
        this.host.bumpPanelDataRevision();
      }
    }, 1500);
  }

  private syncPostMutationGitReview(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    includeStatusIfFetching: boolean = false
  ): GitReviewDto | null {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return null;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    const preSnap = this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    if (preSnap !== null) {
      if (preSnap.status !== undefined) {
        tracker.lastStatus = preSnap.status;
      }
      const preEpoch = this.readSnapIdentityEpoch(preSnap);
      const preStatusEpoch = this.readSnapStatusIdentityEpoch(preSnap);
      if (preEpoch > tracker.lastObservedIdentityEpoch && preStatusEpoch === preEpoch) {
        tracker.lastObservedIdentityEpoch = preEpoch;
      }
      const preStatusRev = this.readSnapStatusRevision(preSnap);
      if (preStatusEpoch === preEpoch && preStatusRev > tracker.lastObservedStatusRevision) {
        tracker.lastObservedStatusRevision = preStatusRev;
      }
      const preErrRev = this.readSnapDiffErrorRevision(preSnap);
      if (preErrRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = preErrRev;
      }
      const preDiffRev =
        typeof preSnap.diff_revision === 'number' && preSnap.diff_revision > 0
          ? preSnap.diff_revision
          : 0;
      const preFocusPath = this.normalizeGitFocusPath(preSnap.selected_path ?? null);
      const slotMatched =
        preSnap.staged === staged &&
        preFocusPath === tracker.focusPath &&
        preEpoch >= tracker.lastObservedIdentityEpoch;
      if (slotMatched && preDiffRev > 0) {
        if (preEpoch > tracker.lastObservedIdentityEpoch) {
          tracker.lastObservedIdentityEpoch = preEpoch;
        }
        this.clearGitDiffSettleTimer(tracker);
        tracker.dirtyWhileHidden = false;
        tracker.modeState = 'confirmed';
        tracker.baselineDiffRevision = preDiffRev;
        tracker.confirmedDiffRevision = preDiffRev;
        tracker.cachedSnapshot = preSnap;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        tracker.pendingErrorRecovery = false;
        return preSnap;
      }
      if (preSnap.diff_in_flight === true) {
        if (tracker.modeState !== 'loading' || tracker.baselineDiffRevision !== 0) {
          this.adoptInFlightGitReviewFetch(tracker, preSnap);
        }
        return null;
      }
      if (preSnap.status_reverify_pending === true) {
        return null;
      }
      if (
        preSnap.status !== null &&
        preSnap.status !== undefined &&
        !gitStatusMayHaveDiffForSlot(preSnap.status, tracker.focusPath, staged)
      ) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.dirtyWhileHidden = false;
        tracker.modeState = 'unverified';
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        return null;
      }
    }
    this.requestScopedGitReviewFetch(
      cleanHost,
      cleanCwd,
      staged,
      focusPath,
      includeStatusIfFetching,
      preSnap
    );
    return null;
  }

  public onScopedGitDirtyArrived(hostId: string, cwd: string): void {
    const cleanHost = hostId.trim();
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (cleanHost.length === 0 || normCwd.length === 0) {
      return;
    }
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (tracker.hostId !== cleanHost || tracker.normCwd !== normCwd) {
        return;
      }
      if (!this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        tracker.dirtyWhileHidden = true;
        tracker.cachedSnapshot = null;
        return;
      }
      tracker.dirtyWhileHidden = false;
      const snap = this.safeReadGitReviewSnapshot(
        cleanHost,
        tracker.rawCwd,
        tracker.focusPath,
        tracker.staged
      );
      if (snap === null) {
        return;
      }
      if (snap.status !== undefined) {
        tracker.lastStatus = snap.status;
        if (
          cleanHost === this.host.getSelectedHostId() &&
          cwdPathsEquivalent(tracker.rawCwd, this.host.getActiveCwd())
        ) {
          this.gitStatus = snap.status;
          this.host.onGitStatusSynced(snap.status);
        }
      }
      const snapDiffRev =
        typeof snap.diff_revision === 'number' && snap.diff_revision > 0 ? snap.diff_revision : 0;
      const snapStatusRev = this.readSnapStatusRevision(snap);
      const snapIdentityEpoch = this.readSnapIdentityEpoch(snap);
      const snapStatusIdentityEpoch = this.readSnapStatusIdentityEpoch(snap);
      const snapErrorRev = this.readSnapDiffErrorRevision(snap);
      const prevObservedStatusRev = tracker.lastObservedStatusRevision;
      if (
        snapStatusIdentityEpoch === snapIdentityEpoch &&
        snapStatusRev > tracker.lastObservedStatusRevision
      ) {
        tracker.lastObservedStatusRevision = snapStatusRev;
      }

      if (snapIdentityEpoch > tracker.lastObservedIdentityEpoch) {
        if (snapErrorRev > tracker.lastHandledErrorRevision) {
          tracker.lastHandledErrorRevision = snapErrorRev;
        }
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        if (snap.staged === tracker.staged && snapDiffRev > 0) {
          tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
          tracker.modeState = 'confirmed';
          tracker.baselineDiffRevision = snapDiffRev;
          tracker.confirmedDiffRevision = snapDiffRev;
          tracker.cachedSnapshot = snap;
          return;
        }
        if (snap.diff_in_flight === true) {
          if (snapStatusIdentityEpoch === snapIdentityEpoch) {
            tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
          }
          this.adoptInFlightGitReviewFetch(tracker, snap);
          return;
        }
        if (snapStatusIdentityEpoch !== snapIdentityEpoch) {
          tracker.modeState = 'unverified';
          return;
        }
        tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap
          );
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      let errorJustRegistered = false;
      if (snapErrorRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = snapErrorRev;
        tracker.errorObservedStatusRevision = this.readSnapDiffErrorStatusRevision(
          snap,
          snapStatusRev
        );
        tracker.pendingErrorRecovery = true;
        errorJustRegistered = true;
        if (tracker.modeState === 'loading' && snap.diff_in_flight !== true) {
          this.clearGitDiffSettleTimer(tracker);
          tracker.modeState = 'unverified';
          tracker.cachedSnapshot = null;
        }
      }

      if (snap.staged === tracker.staged && snapDiffRev > tracker.baselineDiffRevision) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.modeState = 'confirmed';
        tracker.baselineDiffRevision = snapDiffRev;
        tracker.confirmedDiffRevision = snapDiffRev;
        tracker.cachedSnapshot = snap;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        tracker.pendingErrorRecovery = false;
        return;
      }

      if (tracker.pendingErrorRecovery && snapStatusRev > tracker.errorObservedStatusRevision) {
        tracker.pendingErrorRecovery = false;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          if (snap.diff_in_flight === true) {
            this.adoptInFlightGitReviewFetch(tracker, snap);
          } else {
            this.requestScopedGitReviewFetch(
              cleanHost,
              tracker.rawCwd,
              tracker.staged,
              tracker.focusPath,
              false,
              snap,
              false
            );
          }
        } else {
          this.clearGitDiffSettleTimer(tracker);
          tracker.modeState = 'unverified';
          tracker.cachedSnapshot = null;
        }
        return;
      }

      if (errorJustRegistered) {
        return;
      }

      if (
        tracker.modeState === 'confirmed' &&
        snap.staged === tracker.staged &&
        snapDiffRev > 0 &&
        snapDiffRev >= tracker.confirmedDiffRevision
      ) {
        tracker.cachedSnapshot = snap;
        return;
      }

      if (tracker.modeState === 'confirmed' && snapDiffRev === 0) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          if (snap.diff_in_flight === true) {
            this.adoptInFlightGitReviewFetch(tracker, snap);
          } else {
            this.requestScopedGitReviewFetch(
              cleanHost,
              tracker.rawCwd,
              tracker.staged,
              tracker.focusPath,
              false,
              snap
            );
          }
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      if (tracker.modeState === 'loading' && snapDiffRev === 0 && snap.diff_in_flight === false) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        if (
          gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged) &&
          tracker.nonErrorLoadingRecoveryBudget > 0
        ) {
          tracker.nonErrorLoadingRecoveryBudget -= 1;
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap,
            false
          );
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      if (
        (tracker.modeState === 'unverified' || tracker.modeState === 'idle') &&
        !tracker.pendingErrorRecovery &&
        snapDiffRev === 0 &&
        snapStatusIdentityEpoch === snapIdentityEpoch &&
        snapStatusRev > prevObservedStatusRev &&
        gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)
      ) {
        if (snap.diff_in_flight === true) {
          this.adoptInFlightGitReviewFetch(tracker, snap);
        } else {
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap,
            false
          );
        }
      }
    });
  }

  public getScopedGitDiffModeState(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): OrbitGitDiffModeState {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return 'idle';
    }
    const tracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
    );
    return tracker !== undefined ? tracker.modeState : 'idle';
  }

  public isScopedGitDiffConfirmed(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    const tracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
    );
    return tracker !== undefined && !tracker.dirtyWhileHidden && tracker.modeState === 'confirmed';
  }

  public loadScopedGitReview(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    triggerRemoteFetch: boolean = false,
    includeStatus: boolean = true,
    reuseInFlight: boolean = false
  ): GitReviewDto | null {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return null;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    const emptySnapshot: GitReviewDto = {
      revision: 0,
      host_id: cleanHost,
      cwd: cleanCwd,
      status: tracker.lastStatus,
      selected_path: tracker.focusPath,
      staged: staged,
      diff_revision: 0,
      raw_diff: '',
      diff_files: []
    };
    if (triggerRemoteFetch || tracker.dirtyWhileHidden) {
      if (reuseInFlight && !tracker.dirtyWhileHidden) {
        const adoptedOrConfirmed = this.syncPostMutationGitReview(
          cleanHost,
          cleanCwd,
          staged,
          focusPath,
          includeStatus
        );
        return adoptedOrConfirmed !== null ? adoptedOrConfirmed : emptySnapshot;
      }
      this.requestScopedGitReviewFetch(
        cleanHost,
        cleanCwd,
        staged,
        focusPath,
        includeStatus || tracker.dirtyWhileHidden
      );
      return emptySnapshot;
    }
    if (tracker.modeState !== 'confirmed') {
      return emptySnapshot;
    }
    if (tracker.cachedSnapshot !== null) {
      return tracker.cachedSnapshot;
    }
    const parsed = this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    if (parsed !== null) {
      tracker.lastStatus = parsed.status;
      if (parsed.staged === staged && parsed.diff_revision > 0) {
        tracker.cachedSnapshot = parsed;
        return parsed;
      }
    }
    return emptySnapshot;
  }

  public async loadScopedGitCollabStatus(
    hostId: string,
    cwd: string
  ): Promise<OrbitScopedGitCollabData> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const empty: OrbitScopedGitCollabData = {
      prStatus: null,
      stashes: [],
      conflicts: [],
      rebaseStatus: null
    };
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return empty;
    }
    const settled = await Promise.all<string | null>([
      bridge.gitPrStatusJson(cleanHost, cleanCwd).catch((): string | null => null),
      bridge.gitStashListJson(cleanHost, cleanCwd).catch((): string | null => null),
      bridge.gitConflictsJson(cleanHost, cleanCwd).catch((): string | null => null),
      bridge.gitRebaseStatusJson(cleanHost, cleanCwd).catch((): string | null => null)
    ]);
    let prStatus: GitPrStatusDto | null = null;
    let stashes: GitStashEntryDto[] = [];
    let conflicts: GitConflictEntryDto[] = [];
    let rebaseStatus: GitRebaseStatusDto | null = null;
    if (settled[0] !== null) {
      try {
        prStatus = JSON.parse(settled[0]) as GitPrStatusDto;
      } catch (_e) {
        prStatus = null;
      }
    }
    if (settled[1] !== null) {
      try {
        stashes = JSON.parse(settled[1]) as GitStashEntryDto[];
      } catch (_e) {
        stashes = [];
      }
    }
    if (settled[2] !== null) {
      try {
        conflicts = JSON.parse(settled[2]) as GitConflictEntryDto[];
      } catch (_e) {
        conflicts = [];
      }
    }
    if (settled[3] !== null) {
      try {
        rebaseStatus = JSON.parse(settled[3]) as GitRebaseStatusDto;
      } catch (_e) {
        rebaseStatus = null;
      }
    }
    return {
      prStatus: prStatus,
      stashes: stashes,
      conflicts: conflicts,
      rebaseStatus: rebaseStatus
    };
  }

  private resolveActiveReviewStagedMode(hostId: string, cwd: string, fallback: boolean): boolean {
    const activeTab = this.host.getSidePanelStore().activeTab;
    if (
      activeTab !== null &&
      activeTab.kind === 'review' &&
      activeTab.hostId === hostId &&
      activeTab.cwd !== null &&
      cwdPathsEquivalent(activeTab.cwd, cwd)
    ) {
      return activeTab.gitStaged === true;
    }
    return fallback;
  }

  private resolveActiveReviewFocusPath(hostId: string, cwd: string): string | null {
    const activeTab = this.host.getSidePanelStore().activeTab;
    if (
      activeTab !== null &&
      activeTab.kind === 'review' &&
      activeTab.hostId === hostId &&
      activeTab.cwd !== null &&
      cwdPathsEquivalent(activeTab.cwd, cwd)
    ) {
      return activeTab.path;
    }
    return null;
  }

  public async gitStageScopedPaths(
    hostId: string,
    cwd: string,
    paths: string[],
    all: boolean
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await bridge.gitStagePathsJson(cleanHost, cleanCwd, paths, all);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToast(all ? 'Staged all changes' : 'Staged file', false);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitStageScopedPaths failed', err as Object);
      this.host.showToast((err as Error).message || 'Stage failed', true);
      return false;
    }
  }

  public async gitUnstageScopedPaths(
    hostId: string,
    cwd: string,
    paths: string[],
    all: boolean
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await bridge.gitUnstagePathsJson(cleanHost, cleanCwd, paths, all);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, true),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToast(all ? 'Unstaged all changes' : 'Unstaged file', false);
      this.host.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitUnstageScopedPaths failed', err as Object);
      this.host.showToast((err as Error).message || 'Unstage failed', true);
      return false;
    }
  }

  public async gitGenerateScopedCommitMessage(hostId: string, cwd: string): Promise<string> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return '';
    }
    try {
      const json = await bridge.gitGenerateCommitMessageJson(cleanHost, cleanCwd);
      const parsed = JSON.parse(json) as GitGeneratedCommitMessageDto;
      if (parsed.message !== undefined && parsed.message.trim().length > 0) {
        return parsed.message.trim();
      }
      if (parsed.subject !== undefined && parsed.subject.trim().length > 0) {
        const body = (parsed.body ?? '').trim();
        return body.length > 0 ? `${parsed.subject.trim()}\n\n${body}` : parsed.subject.trim();
      }
      return '';
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitGenerateScopedCommitMessage failed', err as Object);
      this.host.showToast((err as Error).message || 'Unable to generate commit message', true);
      return '';
    }
  }

  public async gitCommitScoped(
    hostId: string,
    cwd: string,
    message: string,
    amend: boolean
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanMsg = message.trim();
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanMsg.length === 0) {
      return false;
    }
    try {
      const json = await bridge.gitCommitJson(cleanHost, cleanCwd, cleanMsg, amend);
      const res = JSON.parse(json) as GitCommitResultDto;
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToast(`Committed ${res.short_sha}`, false);
      this.host.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCommitScoped failed', err as Object);
      this.host.showToast((err as Error).message || 'Commit failed', true);
      return false;
    }
  }

  public async gitCreateScopedPr(
    hostId: string,
    cwd: string,
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<GitCreatePrResultDto | null> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanTitle = title.trim();
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanTitle.length === 0) {
      return null;
    }
    try {
      const json = await bridge.gitCreatePrJson(
        cleanHost,
        cleanCwd,
        cleanTitle,
        body.trim(),
        base !== null && base.trim().length > 0 ? base.trim() : null,
        draft
      );
      const res = JSON.parse(json) as GitCreatePrResultDto;
      this.bumpGitPanelRev();
      this.host.showToast(`Created PR: ${res.title}`, false);
      this.host.triggerHapticPreset('success');
      return res;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCreateScopedPr failed', err as Object);
      this.host.showToast((err as Error).message || 'Create PR failed', true);
      return null;
    }
  }

  public async gitSaveScopedStash(
    hostId: string,
    cwd: string,
    message: string | null,
    includeUntracked: boolean
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await bridge.gitStashSaveJson(cleanHost, cleanCwd, message, includeUntracked);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToastResource($r('app.string.git_stash_saved_toast'), false);
      return true;
    } catch (err) {
      const rawMsg = ((err as Error).message ?? '').toLowerCase();
      if (rawMsg.indexOf('no local changes') >= 0) {
        this.host.showToastResource($r('app.string.git_stash_no_changes_toast'), true);
      } else {
        this.host.showToastResource($r('app.string.git_stash_failed_toast'), true);
      }
      return false;
    }
  }

  public async gitPopScopedStash(
    hostId: string,
    cwd: string,
    stashRef: string,
    expectedOid: string | null
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || stashRef.trim().length === 0) {
      return false;
    }
    try {
      await bridge.gitStashPopJson(cleanHost, cleanCwd, stashRef, expectedOid);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToast(`Popped ${stashRef}`, false);
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Pop stash failed', true);
      return false;
    }
  }

  public async gitRebaseContinueScoped(hostId: string, cwd: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await bridge.gitRebaseContinueJson(cleanHost, cleanCwd);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToastResource($r('app.string.toast_rebase_continued'), false);
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Rebase continue failed', true);
      return false;
    }
  }

  public async gitRebaseAbortScoped(hostId: string, cwd: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await bridge.gitRebaseAbortJson(cleanHost, cleanCwd);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.bumpGitPanelRev();
      this.host.showToastResource($r('app.string.toast_rebase_aborted'), false);
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Rebase abort failed', true);
      return false;
    }
  }

  public async gitPushScoped(
    hostId: string,
    cwd: string,
    remote: string | null,
    branch: string | null,
    setUpstream: boolean
  ): Promise<OrbitScopedActionOutcome<GitPushResultDto>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const cleanRemote = remote !== null && remote.trim().length > 0 ? remote.trim() : null;
      const cleanBranch = branch !== null && branch.trim().length > 0 ? branch.trim() : null;
      const req: GitPushRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        remote: cleanRemote,
        branch: cleanBranch,
        set_upstream: setUpstream
      };
      const raw = await bridge.gitPushJson(JSON.stringify(req));
      const res = JSON.parse(raw) as GitPushResultDto;
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        true
      );
      this.bumpGitPanelRev();
      return { ok: true, data: res, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitPushScoped failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async gitDiscardScopedFiles(
    hostId: string,
    cwd: string,
    paths: string[],
    includeUntracked: boolean
  ): Promise<OrbitScopedActionOutcome<number>> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || paths.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    const validPaths: string[] = [];
    for (let i = 0; i < paths.length; i += 1) {
      if (paths[i].length > 0 && paths[i].trim().length > 0) {
        validPaths.push(paths[i]);
      }
    }
    if (validPaths.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const req: GitDiscardFilesRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        paths: validPaths,
        include_untracked: includeUntracked
      };
      await bridge.gitDiscardFilesJson(JSON.stringify(req));
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        true
      );
      this.bumpGitPanelRev();
      return { ok: true, data: validPaths.length, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitDiscardScopedFiles failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public highlightScopedWorkspaceCode(
    language: string,
    code: string,
    maxLines: number = 250
  ): HighlightedCodeDto | null {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return null;
    }
    try {
      const capped = Math.max(1, Math.min(250, Math.floor(maxLines)));
      const clipped = clipCodeForSyncHighlightPreview(code, capped);
      const req: HighlightWorkspaceCodeRequestDto = {
        language: language,
        code: clipped.clippedCode,
        max_lines: capped,
        plain_line_numbers: clipped.plainLineNumbers.length > 0 ? clipped.plainLineNumbers : undefined
      };
      const raw = bridge.highlightWorkspaceCodeJson(JSON.stringify(req));
      const parsed = JSON.parse(raw) as HighlightedCodeDto;
      if (clipped.preTruncated) {
        return {
          language: parsed.language,
          lines: parsed.lines,
          total_lines: clipped.totalLines > 0
            ? Math.max(parsed.total_lines, clipped.totalLines)
            : parsed.total_lines,
          total_lines_exact: clipped.totalLinesExact && parsed.total_lines_exact !== false,
          truncated: true
        };
      }
      return {
        language: parsed.language,
        lines: parsed.lines,
        total_lines: parsed.total_lines,
        total_lines_exact: parsed.total_lines_exact !== false,
        truncated: parsed.truncated
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'highlightScopedWorkspaceCode failed', err as Object);
      return null;
    }
  }

  public async highlightScopedWorkspaceCodeAsync(
    language: string,
    code: string,
    maxLines: number = 250
  ): Promise<HighlightedCodeDto | null> {
    const bridge = this.host.getBridge();
    if (bridge === null) {
      return null;
    }
    try {
      const capped = Math.max(1, Math.min(250, Math.floor(maxLines)));
      const clipped = clipCodeForSyncHighlightPreview(code, capped);
      const req: HighlightWorkspaceCodeRequestDto = {
        language: language,
        code: clipped.clippedCode,
        max_lines: capped,
        plain_line_numbers: clipped.plainLineNumbers.length > 0 ? clipped.plainLineNumbers : undefined
      };
      const raw = await bridge.highlightWorkspaceCodeJsonAsync(JSON.stringify(req));
      const parsed = JSON.parse(raw) as HighlightedCodeDto;
      if (clipped.preTruncated) {
        return {
          language: parsed.language,
          lines: parsed.lines,
          total_lines: clipped.totalLines > 0
            ? Math.max(parsed.total_lines, clipped.totalLines)
            : parsed.total_lines,
          total_lines_exact: clipped.totalLinesExact && parsed.total_lines_exact !== false,
          truncated: true
        };
      }
      return {
        language: parsed.language,
        lines: parsed.lines,
        total_lines: parsed.total_lines,
        total_lines_exact: parsed.total_lines_exact !== false,
        truncated: parsed.truncated
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'highlightScopedWorkspaceCodeAsync failed', err as Object);
      return null;
    }
  }
}
