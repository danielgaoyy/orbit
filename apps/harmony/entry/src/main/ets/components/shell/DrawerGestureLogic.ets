/**
 * Native gesture arbitration primitives for the compact (`sm`) overlay sidebar drawer.
 *
 * Prevents horizontal-scrollable conversation elements (Markdown tables, code blocks,
 * math blocks, expanded diff previews, composer attachment strips, or future horizontal
 * `Scroll` / `List` / `Swiper` containers) from simultaneously dragging the sidebar drawer
 * when the user swipes left-to-right (`PanDirection.Right`) to scroll back toward the start.
 *
 * Architecture:
 * - **Layer 1 (primary, universal)**: ArkUI `onGestureRecognizerJudgeBegin` inspects every
 *   competing `GestureRecognizer` in the hit-test response chain (`PanRecognizer` direction +
 *   `ScrollableTargetInfo.isBegin()` / `isEnd()`), automatically covering every descendant
 *   horizontal scrollable including components outside direct edit scope (e.g. `OmniComposer`),
 *   and rejecting diagonal drawer opens once a vertical scrollable recognizer is already active.
 * - **Layer 2 (defense-in-depth)**: `OrbitDrawerHorizontalScrollArbiter` tracks plain,
 *   non-reactive `TouchType.Down` scroller snapshots, per-`fingerId` blocking sets, and
 *   user-initiated horizontal scroll deltas (`ScrollState.Scroll` + `ScrollSource.DRAG` /
 *   `SCROLL_BAR`) so neither fast single strokes that cross `xOffset = 0` before `distance = 16 vp`
 *   nor single-stroke left-then-right reversals can slip through — while locking horizontal scroll
 *   jitter once a compact drawer swipe is committed (`setDrawerSwipeActive(true)`), isolating
 *   `bindSheet` horizontal scrolls (`ignoreDrawerArbiter` / `notifySheetDismissed()`), and letting
 *   fresh swipes at `xOffset = 0`, non-overflowing elements, and normal prose open the drawer smoothly.
 */

export const ORBIT_COMPACT_DRAWER_OPEN_PAN_TAG: string = 'orbit_compact_drawer_open_pan';
export const ORBIT_COMPACT_DRAWER_CLOSE_PAN_TAG: string = 'orbit_compact_drawer_close_pan';
export const ORBIT_HSCROLL_BEGIN_EPSILON_VP: number = 0.5;
export const ORBIT_HSCROLL_DELTA_EPSILON_VP: number = 0.25;
export const ORBIT_CLICK_DISTANCE_THRESHOLD_VP: number = 10;
export const ORBIT_DRAWER_SWIPE_CLICK_SUPPRESS_MS: number = 260;
export const ORBIT_SYSTEM_BACK_EDGE_EXCLUSION_VP: number = 24;

export type OrbitDrawerSwipeKind = 'open_right' | 'close_left';

export interface OrbitDrawerCompetingRecognizerSnapshot {
  readonly isSelf: boolean;
  readonly isValid: boolean;
  readonly isEnabled: boolean;
  readonly isBuiltIn: boolean;
  readonly isPanGesture: boolean;
  readonly supportsTargetPan: boolean;
  readonly isHorizontalOnlyPan: boolean;
  readonly isScrollableTarget: boolean;
  readonly isAtBegin: boolean;
  readonly isAtEnd: boolean;
  readonly isActiveSuccess: boolean;
}

export interface OrbitHorizontalScrollerSample {
  readonly offsetKnown: boolean;
  readonly xOffsetVp: number;
  readonly isAtEnd: boolean;
}

/**
 * Returns `true` when `direction` can recognize horizontal drags matching `swipeKind`.
 * Uses explicit enum comparisons before bitwise fallback so results stay invariant under
 * HarmonyOS bitmask values (`Left=1, Right=2, Horizontal=3, Vertical=12, All=15`) as well
 * as composite combinations (`PanDirection.Right | PanDirection.Up`).
 */
export function doesPanDirectionConflictWithDrawerSwipe(
  direction: PanDirection,
  swipeKind: OrbitDrawerSwipeKind
): boolean {
  if (
    direction === PanDirection.None ||
    direction === PanDirection.Vertical ||
    direction === PanDirection.Up ||
    direction === PanDirection.Down
  ) {
    return false;
  }
  if (swipeKind === 'open_right') {
    if (direction === PanDirection.Left) {
      return false;
    }
    if (
      direction === PanDirection.Horizontal ||
      direction === PanDirection.Right ||
      direction === PanDirection.All
    ) {
      return true;
    }
    return (direction & PanDirection.Right) !== 0;
  }
  if (direction === PanDirection.Right) {
    return false;
  }
  if (
    direction === PanDirection.Horizontal ||
    direction === PanDirection.Left ||
    direction === PanDirection.All
  ) {
    return true;
  }
  return (direction & PanDirection.Left) !== 0;
}

/**
 * Returns `true` only when `direction` is strictly horizontal and includes `swipeKind`
 * (excluding `PanDirection.All` and vertical composites so non-scrollable `Text` recognizers
 * never falsely suppress drawer swipes on prose).
 */
export function isHorizontalOnlyPanDirectionForDrawerSwipe(
  direction: PanDirection,
  swipeKind: OrbitDrawerSwipeKind
): boolean {
  if (direction === PanDirection.Horizontal) {
    return true;
  }
  return swipeKind === 'open_right'
    ? direction === PanDirection.Right
    : direction === PanDirection.Left;
}

/**
 * A horizontal scrollable blocks a drawer swipe only when it still has room to scroll in the
 * swipe's direction (i.e. `!isAtBegin` for `open_right`, `!isAtEnd` for `close_left`).
 *
 * When a wide table/code block is already resting at its far-left edge (`isAtBegin === true`),
 * a **fresh** left-to-right swipe yields to the sidebar drawer so the user can open it without
 * leaving the table. Mid-stroke edge crossings (e.g. slight right offset `0 < xOffset < 16 vp`
 * or single-stroke left-then-right reversals starting at `0`) are blocked for the full touch
 * lifetime by `OrbitDrawerHorizontalScrollArbiter` (Layer 2).
 */
export function isHorizontalScrollableBlockingDrawerSwipe(
  isAtBegin: boolean,
  isAtEnd: boolean,
  swipeKind: OrbitDrawerSwipeKind = 'open_right'
): boolean {
  return swipeKind === 'open_right' ? !isAtBegin : !isAtEnd;
}

/**
 * Same directional boundary predicate evaluated from a `Scroller` snapshot (for `open_right`).
 * Uses `Math.abs(xOffsetVp)` so both positive scrolled offsets and active negative spring
 * overscroll bounces block the drawer until the scroller settles back at `xOffset = 0`.
 */
export function isHorizontalScrollOffsetBlockingDrawerSwipe(
  xOffsetVp: number,
  isAtEnd: boolean
): boolean {
  if (!Number.isFinite(xOffsetVp)) {
    return false;
  }
  const isAtBegin: boolean = Math.abs(xOffsetVp) <= ORBIT_HSCROLL_BEGIN_EPSILON_VP;
  return isHorizontalScrollableBlockingDrawerSwipe(isAtBegin, isAtEnd, 'open_right');
}

/**
 * Pure decision rule for a single competing recognizer snapshot inside `onGestureRecognizerJudgeBegin`.
 */
export function shouldRejectDrawerSwipeForRecognizer(
  snapshot: OrbitDrawerCompetingRecognizerSnapshot,
  swipeKind: OrbitDrawerSwipeKind = 'open_right'
): boolean {
  if (snapshot.isSelf || !snapshot.isValid || !snapshot.isEnabled || !snapshot.isPanGesture) {
    return false;
  }
  if (snapshot.isScrollableTarget) {
    if (!snapshot.supportsTargetPan) {
      // Reject compact drawer open once a competing vertical (or non-matching) scrollable
      // pan recognizer has already entered `GestureRecognizerState.SUCCESSFUL`, preventing a
      // diagonal swipe from scrolling the vertical `List` and pulling open the drawer together.
      return swipeKind === 'open_right' && snapshot.isActiveSuccess;
    }
    return isHorizontalScrollableBlockingDrawerSwipe(
      snapshot.isAtBegin,
      snapshot.isAtEnd,
      swipeKind
    );
  }
  return snapshot.isHorizontalOnlyPan && snapshot.isActiveSuccess;
}

/**
 * Pure decision rule over the full array of competing recognizer snapshots.
 */
export function shouldRejectDrawerSwipeForRecognizers(
  snapshots: OrbitDrawerCompetingRecognizerSnapshot[],
  swipeKind: OrbitDrawerSwipeKind = 'open_right'
): boolean {
  for (let i = 0; i < snapshots.length; i++) {
    if (shouldRejectDrawerSwipeForRecognizer(snapshots[i], swipeKind)) {
      return true;
    }
  }
  return false;
}

/**
 * Pure helper mirroring `OrbitCommonControls.isUserInitiatedScrollSource` without pulling UI imports
 * so this module stays dependency-free for unit tests.
 */
export function isUserHorizontalDragScroll(
  scrollState: ScrollState,
  scrollSource: ScrollSource
): boolean {
  return (
    scrollState === ScrollState.Scroll &&
    (scrollSource === ScrollSource.DRAG || scrollSource === ScrollSource.SCROLL_BAR)
  );
}

/**
 * Lightweight, non-reactive per-touch arbiter shared across stage horizontal `Scroll` containers
 * and the compact overlay drawer host. All fields are plain primitives/sets (zero UI invalidation).
 *
 * `onHorizontalScrollTouchDown` and `onHostTouchDown` correlate by `TouchEvent.timestamp` so state
 * updates are order-independent and a new single-finger touch outside any horizontal `Scroll`
 * (e.g. on normal prose) unconditionally clears prior flags — even if a previous `TouchType.Up`
 * was dropped by the system.
 */
export class OrbitDrawerHorizontalScrollArbiter {
  private activeTouchDownTs: number = -1;
  private lastHScrollTouchDownTs: number = -1;
  private lastHScrollDownBlocksOpen: boolean = false;
  private activeTouchStartedOnAnyHScroll: boolean = false;
  private activeTouchBlocksOpen: boolean = false;
  private activeTouchScrolledHorizontally: boolean = false;
  private activeTouchStartedInSystemBackEdge: boolean = false;
  private drawerSwipeActive: boolean = false;
  private suppressClickUntilMs: number = 0;
  private readonly activeHScrollFingerIds: Set<number> = new Set<number>();
  private readonly blockingFingerIds: Set<number> = new Set<number>();
  private hasUntrackedHScrollTouch: boolean = false;
  private hasUntrackedBlockingTouch: boolean = false;

  public setDrawerSwipeActive(active: boolean, nowMs: number = Date.now()): void {
    const wasActive: boolean = this.drawerSwipeActive;
    this.drawerSwipeActive = active;
    if (active) {
      this.suppressClickUntilMs = 0;
    } else if (wasActive) {
      this.suppressClickUntilMs = nowMs + ORBIT_DRAWER_SWIPE_CLICK_SUPPRESS_MS;
    }
  }

  public isDrawerSwipeActive(): boolean {
    return this.drawerSwipeActive;
  }

  public shouldSuppressDrawerSwipeClick(nowMs: number = Date.now()): boolean {
    if (this.drawerSwipeActive) {
      return true;
    }
    if (this.suppressClickUntilMs > nowMs) {
      return true;
    }
    this.suppressClickUntilMs = 0;
    return false;
  }

  public onHorizontalScrollTouchDown(
    timestampNs: number,
    xOffsetVp: number,
    isAtEnd: boolean,
    offsetKnown: boolean,
    activeTouchCount: number,
    fingerId: number = -1
  ): void {
    const blocks: boolean = offsetKnown
      ? isHorizontalScrollOffsetBlockingDrawerSwipe(xOffsetVp, isAtEnd)
      : false;
    const isFreshPrimaryTouch: boolean = activeTouchCount <= 1;
    const hasFingerId: boolean = Number.isFinite(fingerId) && fingerId >= 0;

    if (timestampNs === this.lastHScrollTouchDownTs) {
      this.lastHScrollDownBlocksOpen = this.lastHScrollDownBlocksOpen || blocks;
    } else if (isFreshPrimaryTouch) {
      this.lastHScrollTouchDownTs = timestampNs;
      this.lastHScrollDownBlocksOpen = blocks;
    } else {
      this.lastHScrollTouchDownTs = timestampNs;
      this.lastHScrollDownBlocksOpen = this.activeTouchBlocksOpen || blocks;
    }

    if (isFreshPrimaryTouch && timestampNs !== this.activeTouchDownTs) {
      this.activeTouchDownTs = timestampNs;
      this.activeTouchStartedOnAnyHScroll = true;
      this.activeTouchBlocksOpen = blocks;
      this.activeTouchScrolledHorizontally = false;
      this.activeHScrollFingerIds.clear();
      this.blockingFingerIds.clear();
      this.hasUntrackedHScrollTouch = false;
      this.hasUntrackedBlockingTouch = false;
    } else {
      this.activeTouchStartedOnAnyHScroll = true;
      this.activeTouchBlocksOpen = this.activeTouchBlocksOpen || blocks;
    }

    if (hasFingerId) {
      this.activeHScrollFingerIds.add(fingerId);
      if (blocks) {
        this.blockingFingerIds.add(fingerId);
      }
    } else {
      this.hasUntrackedHScrollTouch = true;
      if (blocks) {
        this.hasUntrackedBlockingTouch = true;
      }
    }
  }

  public onHostTouchDown(
    timestampNs: number,
    activeTouchCount: number,
    startWindowX: number = -1
  ): void {
    if (activeTouchCount > 1 && this.activeTouchDownTs !== -1) {
      return;
    }
    this.activeTouchDownTs = timestampNs;
    this.activeTouchScrolledHorizontally = false;
    this.activeTouchStartedInSystemBackEdge =
      Number.isFinite(startWindowX) &&
      startWindowX >= 0 &&
      startWindowX < ORBIT_SYSTEM_BACK_EDGE_EXCLUSION_VP;
    if (this.lastHScrollTouchDownTs === timestampNs) {
      this.activeTouchStartedOnAnyHScroll = true;
      this.activeTouchBlocksOpen = this.lastHScrollDownBlocksOpen;
    } else {
      this.activeTouchStartedOnAnyHScroll = false;
      this.activeTouchBlocksOpen = false;
      this.activeHScrollFingerIds.clear();
      this.blockingFingerIds.clear();
      this.hasUntrackedHScrollTouch = false;
      this.hasUntrackedBlockingTouch = false;
    }
  }

  public onTouchFingerUp(fingerId: number, remainingActiveTouchCount: number): void {
    if (remainingActiveTouchCount <= 0) {
      this.onHostTouchEnd();
      return;
    }
    if (!Number.isFinite(fingerId) || fingerId < 0) {
      return;
    }
    const removedBlocking: boolean = this.blockingFingerIds.delete(fingerId);
    const removedHScroll: boolean = this.activeHScrollFingerIds.delete(fingerId);
    if (!removedBlocking && !removedHScroll) {
      return;
    }
    if (!this.hasUntrackedBlockingTouch) {
      this.activeTouchBlocksOpen = this.blockingFingerIds.size > 0;
    }
    if (!this.hasUntrackedHScrollTouch && this.activeHScrollFingerIds.size === 0) {
      this.activeTouchStartedOnAnyHScroll = false;
      this.activeTouchScrolledHorizontally = false;
      this.lastHScrollDownBlocksOpen = false;
    }
  }

  public onHorizontalScrollWillDrag(
    xDeltaVp: number,
    isUserDrag: boolean,
    isScrollableBlocking: boolean
  ): void {
    if (
      this.drawerSwipeActive ||
      !isUserDrag ||
      !this.activeTouchStartedOnAnyHScroll ||
      !isScrollableBlocking ||
      !Number.isFinite(xDeltaVp)
    ) {
      return;
    }
    if (Math.abs(xDeltaVp) > ORBIT_HSCROLL_DELTA_EPSILON_VP) {
      this.activeTouchScrolledHorizontally = true;
    }
  }

  public onHorizontalScrollDidMove(xDeltaVp: number, isActiveScrollState: boolean): void {
    if (
      this.drawerSwipeActive ||
      !isActiveScrollState ||
      !this.activeTouchStartedOnAnyHScroll ||
      !Number.isFinite(xDeltaVp)
    ) {
      return;
    }
    if (Math.abs(xDeltaVp) > ORBIT_HSCROLL_DELTA_EPSILON_VP) {
      this.activeTouchScrolledHorizontally = true;
    }
  }

  public onHostTouchEnd(): void {
    this.activeTouchDownTs = -1;
    this.lastHScrollTouchDownTs = -1;
    this.lastHScrollDownBlocksOpen = false;
    this.activeTouchStartedOnAnyHScroll = false;
    this.activeTouchBlocksOpen = false;
    this.activeTouchScrolledHorizontally = false;
    this.activeTouchStartedInSystemBackEdge = false;
    this.activeHScrollFingerIds.clear();
    this.blockingFingerIds.clear();
    this.hasUntrackedHScrollTouch = false;
    this.hasUntrackedBlockingTouch = false;
  }

  public reset(): void {
    this.onHostTouchEnd();
    this.drawerSwipeActive = false;
    this.suppressClickUntilMs = 0;
  }

  public notifySheetDismissed(): void {
    this.reset();
  }

  public shouldBlockDrawerOpen(): boolean {
    return (
      this.activeTouchStartedInSystemBackEdge ||
      this.activeTouchBlocksOpen ||
      this.activeTouchScrolledHorizontally
    );
  }

  public isActiveTouchInsideHorizontalScroll(): boolean {
    return this.activeTouchStartedOnAnyHScroll;
  }

  public blockingFingerCount(): number {
    return this.blockingFingerIds.size;
  }
}

export const orbitDrawerHorizontalScrollArbiter: OrbitDrawerHorizontalScrollArbiter =
  new OrbitDrawerHorizontalScrollArbiter();

export function resetOrbitDrawerHorizontalScrollArbiter(): void {
  orbitDrawerHorizontalScrollArbiter.reset();
}

export function notifyOrbitDrawerSheetDismissed(): void {
  orbitDrawerHorizontalScrollArbiter.notifySheetDismissed();
}

export function shouldSuppressDrawerSwipeClick(nowMs: number = Date.now()): boolean {
  return orbitDrawerHorizontalScrollArbiter.shouldSuppressDrawerSwipeClick(nowMs);
}

export function guardClickAgainstDrawerSwipe(action: () => void): void {
  if (shouldSuppressDrawerSwipeClick()) {
    return;
  }
  action();
}

function countActiveTouchPoints(touches: TouchObject[]): number {
  let active: number = 0;
  for (let i = 0; i < touches.length; i++) {
    const pointType: TouchType = touches[i].type;
    if (pointType !== TouchType.Up && pointType !== TouchType.Cancel) {
      active += 1;
    }
  }
  return active;
}

function collectFingerIdsForTypes(
  event: TouchEvent,
  matchDown: boolean
): number[] {
  const ids: number[] = [];
  const source: TouchObject[] = event.changedTouches.length > 0 ? event.changedTouches : event.touches;
  for (let i = 0; i < source.length; i++) {
    const pt: TouchObject = source[i];
    const matches: boolean = matchDown
      ? pt.type === TouchType.Down
      : (pt.type === TouchType.Up || pt.type === TouchType.Cancel);
    if (matches && Number.isFinite(pt.id) && pt.id >= 0 && ids.indexOf(pt.id) < 0) {
      ids.push(pt.id);
    }
  }
  return ids;
}

export function sampleOrbitHorizontalScroller(scroller: Scroller): OrbitHorizontalScrollerSample {
  try {
    const off: OffsetResult | undefined = scroller.offset();
    if (off === undefined || !Number.isFinite(off.xOffset)) {
      return {
        offsetKnown: false,
        xOffsetVp: 0,
        isAtEnd: true
      };
    }
    const atEnd: boolean = scroller.isAtEnd();
    return {
      offsetKnown: true,
      xOffsetVp: off.xOffset,
      isAtEnd: atEnd
    };
  } catch (_err) {
    return {
      offsetKnown: false,
      xOffsetVp: 0,
      isAtEnd: true
    };
  }
}

/**
 * Reads `TouchEvent.timestamp` (inherited from `BaseEvent.timestamp`, API 8+ on all device types).
 * In HarmonyOS API 26 SDK, `SyscapChecker` keys `common.d.ts` checks solely by `timestamp:number`
 * without class qualification, falsely colliding with wearable-only `CrownEvent.timestamp`.
 */
function readTouchEventTimestampNs(event: TouchEvent): number {
  // @SuppressWarnings syscap
  const timestampNs: number = event.timestamp;
  return timestampNs;
}

export function handleOrbitHorizontalScrollTouch(
  event: TouchEvent,
  scroller: Scroller,
  ignoreDrawerArbiter: boolean = false
): void {
  if (ignoreDrawerArbiter) {
    return;
  }
  if (event.type === TouchType.Down) {
    const sample: OrbitHorizontalScrollerSample = sampleOrbitHorizontalScroller(scroller);
    const activeCount: number = Math.max(1, countActiveTouchPoints(event.touches));
    const tsNs: number = readTouchEventTimestampNs(event);
    const downIds: number[] = collectFingerIdsForTypes(event, true);
    if (downIds.length === 0) {
      orbitDrawerHorizontalScrollArbiter.onHorizontalScrollTouchDown(
        tsNs,
        sample.xOffsetVp,
        sample.isAtEnd,
        sample.offsetKnown,
        activeCount
      );
    } else {
      for (let i = 0; i < downIds.length; i++) {
        orbitDrawerHorizontalScrollArbiter.onHorizontalScrollTouchDown(
          tsNs,
          sample.xOffsetVp,
          sample.isAtEnd,
          sample.offsetKnown,
          activeCount,
          downIds[i]
        );
      }
    }
    return;
  }
  if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
    const remaining: number = countActiveTouchPoints(event.touches);
    if (remaining === 0 || (event.type === TouchType.Cancel && event.touches.length <= 1)) {
      orbitDrawerHorizontalScrollArbiter.onHostTouchEnd();
      return;
    }
    const liftedIds: number[] = collectFingerIdsForTypes(event, false);
    for (let i = 0; i < liftedIds.length; i++) {
      orbitDrawerHorizontalScrollArbiter.onTouchFingerUp(liftedIds[i], remaining);
    }
  }
}

export function handleOrbitHorizontalWillScroll(
  xOffset: number,
  scrollState: ScrollState,
  scrollSource: ScrollSource,
  scroller: Scroller,
  drawerSwipeActive: boolean = false,
  ignoreDrawerArbiter: boolean = false
): OffsetResult | void {
  if (ignoreDrawerArbiter) {
    return;
  }
  if (drawerSwipeActive || orbitDrawerHorizontalScrollArbiter.isDrawerSwipeActive()) {
    return { xOffset: 0, yOffset: 0 };
  }
  const isUserDrag: boolean = isUserHorizontalDragScroll(scrollState, scrollSource);
  if (!isUserDrag || !Number.isFinite(xOffset) || Math.abs(xOffset) <= ORBIT_HSCROLL_DELTA_EPSILON_VP) {
    return;
  }
  const sample: OrbitHorizontalScrollerSample = sampleOrbitHorizontalScroller(scroller);
  // In ArkUI `Scroll.onWillScroll`, positive `xOffset` scrolls content toward the end (finger
  // right->left), while negative `xOffset` pulls back toward the start (finger left->right).
  // When resting at `xOffset = 0`, an attempted negative drag past the start edge must NOT block
  // opening the sidebar; only real horizontal travel (`!isAtBegin` or `xOffset > 0 && !isAtEnd`)
  // latches the touch against mid-stroke drawer activation.
  const canScrollInDragDirection: boolean = sample.offsetKnown
    ? (isHorizontalScrollOffsetBlockingDrawerSwipe(sample.xOffsetVp, sample.isAtEnd) ||
        (xOffset > ORBIT_HSCROLL_DELTA_EPSILON_VP && !sample.isAtEnd))
    : false;
  orbitDrawerHorizontalScrollArbiter.onHorizontalScrollWillDrag(
    xOffset,
    isUserDrag,
    canScrollInDragDirection
  );
}

export function handleOrbitHorizontalDidScroll(
  xOffset: number,
  scrollState: ScrollState,
  ignoreDrawerArbiter: boolean = false
): void {
  if (ignoreDrawerArbiter) {
    return;
  }
  orbitDrawerHorizontalScrollArbiter.onHorizontalScrollDidMove(
    xOffset,
    scrollState === ScrollState.Scroll
  );
}

function readPrimaryTouchStartWindowX(event: TouchEvent): number {
  const source: TouchObject[] = event.changedTouches.length > 0 ? event.changedTouches : event.touches;
  for (let i = 0; i < source.length; i++) {
    if (source[i].type === TouchType.Down && Number.isFinite(source[i].windowX)) {
      return source[i].windowX;
    }
  }
  if (event.touches.length > 0 && Number.isFinite(event.touches[0].windowX)) {
    return event.touches[0].windowX;
  }
  return -1;
}

export function handleOrbitCompactDrawerHostTouch(event: TouchEvent): void {
  if (event.type === TouchType.Down) {
    const activeCount: number = Math.max(1, countActiveTouchPoints(event.touches));
    const startWindowX: number = readPrimaryTouchStartWindowX(event);
    orbitDrawerHorizontalScrollArbiter.onHostTouchDown(
      readTouchEventTimestampNs(event),
      activeCount,
      startWindowX
    );
    return;
  }
  if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
    const remaining: number = countActiveTouchPoints(event.touches);
    if (remaining === 0 || (event.type === TouchType.Cancel && event.touches.length <= 1)) {
      orbitDrawerHorizontalScrollArbiter.onHostTouchEnd();
      return;
    }
    const liftedIds: number[] = collectFingerIdsForTypes(event, false);
    for (let i = 0; i < liftedIds.length; i++) {
      orbitDrawerHorizontalScrollArbiter.onTouchFingerUp(liftedIds[i], remaining);
    }
  }
}

export function isTaggedCustomPanRecognizer(
  recognizer: GestureRecognizer,
  expectedTag: string
): boolean {
  try {
    return (
      !recognizer.isBuiltIn() &&
      recognizer.getType() === GestureControl.GestureType.PAN_GESTURE &&
      recognizer.getTag() === expectedTag
    );
  } catch (_err) {
    return false;
  }
}

function readPanRecognizerDirection(recognizer: GestureRecognizer): PanDirection {
  if (!(recognizer instanceof PanRecognizer)) {
    return PanDirection.None;
  }
  const panRecognizer: PanRecognizer = recognizer as PanRecognizer;
  try {
    return panRecognizer.getDirection();
  } catch (_err) {
    try {
      const options: PanGestureOptions = panRecognizer.getPanGestureOptions();
      return options.getDirection();
    } catch (_fallbackErr) {
      return PanDirection.None;
    }
  }
}

export function snapshotCompetingGestureRecognizer(
  other: GestureRecognizer,
  current: GestureRecognizer,
  swipeKind: OrbitDrawerSwipeKind,
  selfTag: string
): OrbitDrawerCompetingRecognizerSnapshot {
  let isValid: boolean = false;
  let isEnabled: boolean = false;
  let isBuiltIn: boolean = false;
  let isPanGesture: boolean = false;
  let isSelf: boolean = other === current;
  let isActiveSuccess: boolean = false;
  try {
    isValid = other.isValid();
    if (!isValid) {
      return {
        isSelf: isSelf,
        isValid: false,
        isEnabled: false,
        isBuiltIn: false,
        isPanGesture: false,
        supportsTargetPan: false,
        isHorizontalOnlyPan: false,
        isScrollableTarget: false,
        isAtBegin: true,
        isAtEnd: true,
        isActiveSuccess: false
      };
    }
    if (!isSelf && other.getTag() === selfTag) {
      isSelf = true;
    }
    isEnabled = other.isEnabled();
    isBuiltIn = other.isBuiltIn();
    isPanGesture = other.getType() === GestureControl.GestureType.PAN_GESTURE;
    isActiveSuccess = other.getState() === GestureRecognizerState.SUCCESSFUL;
  } catch (_err) {
    return {
      isSelf: isSelf,
      isValid: false,
      isEnabled: false,
      isBuiltIn: false,
      isPanGesture: false,
      supportsTargetPan: false,
      isHorizontalOnlyPan: false,
      isScrollableTarget: false,
      isAtBegin: true,
      isAtEnd: true,
      isActiveSuccess: false
    };
  }

  if (isSelf || !isEnabled || !isPanGesture) {
    return {
      isSelf: isSelf,
      isValid: isValid,
      isEnabled: isEnabled,
      isBuiltIn: isBuiltIn,
      isPanGesture: isPanGesture,
      supportsTargetPan: false,
      isHorizontalOnlyPan: false,
      isScrollableTarget: false,
      isAtBegin: true,
      isAtEnd: true,
      isActiveSuccess: isActiveSuccess
    };
  }

  const direction: PanDirection = readPanRecognizerDirection(other);
  const supportsTargetPan: boolean = doesPanDirectionConflictWithDrawerSwipe(direction, swipeKind);
  const isHorizontalOnlyPan: boolean = isHorizontalOnlyPanDirectionForDrawerSwipe(direction, swipeKind);

  let isScrollableTarget: boolean = false;
  let isAtBegin: boolean = true;
  let isAtEnd: boolean = true;
  try {
    const targetInfo: EventTargetInfo = other.getEventTargetInfo();
    if (targetInfo instanceof ScrollableTargetInfo) {
      const scrollableTarget: ScrollableTargetInfo = targetInfo as ScrollableTargetInfo;
      isScrollableTarget = true;
      isAtBegin = scrollableTarget.isBegin();
      isAtEnd = scrollableTarget.isEnd();
    }
  } catch (_err) {
    isScrollableTarget = false;
    isAtBegin = true;
    isAtEnd = true;
  }

  return {
    isSelf: isSelf,
    isValid: isValid,
    isEnabled: isEnabled,
    isBuiltIn: isBuiltIn,
    isPanGesture: isPanGesture,
    supportsTargetPan: supportsTargetPan,
    isHorizontalOnlyPan: isHorizontalOnlyPan,
    isScrollableTarget: isScrollableTarget,
    isAtBegin: isAtBegin,
    isAtEnd: isAtEnd,
    isActiveSuccess: isActiveSuccess
  };
}

export function hasCompetingHorizontalRecognizer(
  current: GestureRecognizer,
  recognizers: Array<GestureRecognizer>,
  swipeKind: OrbitDrawerSwipeKind,
  selfTag: string
): boolean {
  for (let i = 0; i < recognizers.length; i++) {
    const snapshot: OrbitDrawerCompetingRecognizerSnapshot = snapshotCompetingGestureRecognizer(
      recognizers[i],
      current,
      swipeKind,
      selfTag
    );
    if (shouldRejectDrawerSwipeForRecognizer(snapshot, swipeKind)) {
      return true;
    }
  }
  return false;
}
