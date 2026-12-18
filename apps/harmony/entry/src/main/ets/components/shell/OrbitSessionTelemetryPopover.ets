import {
  ContextOccupancyBreakdownDto,
  ContextOccupancySegmentDto,
  ConversationFailoverStateDto,
  ProviderAccountSlotDto,
  ProviderQuotaDto,
  SessionUsageDto
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitSpinner } from '../common/OrbitCommonControls';
import { ContextOccupancyLevel } from '../composer/ComposerDispatchLogic';
import {
  formatCompactTokens,
  resolveActiveContextOccupancy,
  resolveOccupancyFreeTokens,
  resolveOccupancyLevel,
  resolveOccupancyPercent,
  resolveOccupancySegmentLabel,
  resolveOccupancyVisibleSegments
} from '../composer/ContextOccupancyPill';
import {
  MobileProviderQuotaVm,
  MobileQuotaWindowKind,
  MobileQuotaWindowVm,
  normalizeMobileAccountSlotId,
  projectMobileQuotas
} from '../settings/OrbitSettingsUsageModel';

interface TelemetryQuotaCardItem {
  readonly key: string;
  readonly window: MobileQuotaWindowVm;
}

interface TelemetryQuotaPair {
  readonly items: TelemetryQuotaCardItem[];
  readonly providerLabel: string;
}

interface TelemetrySessionTokensSummary {
  readonly inputTokens: number;
  readonly outputTokens: number;
  readonly cacheReadTokens: number;
  readonly totalTokens: number;
  readonly cacheHitPercent: number;
  readonly hasAny: boolean;
}

function canonicalTelemetryProvider(raw: string | null | undefined): string {
  const s = (raw ?? '').trim().toLowerCase();
  if (s === 'agy') {
    return 'antigravity';
  }
  if (s === 'claude') {
    return 'claude_code';
  }
  return s;
}

function isSubscriptionQuotaWindowKind(kind: MobileQuotaWindowKind): boolean {
  return kind === 'five_hour' || kind === 'weekly' || kind === 'weekly_opus';
}

function resolveQuotaWindowPriority(kind: MobileQuotaWindowKind): number {
  if (kind === 'five_hour') {
    return 0;
  }
  if (kind === 'weekly') {
    return 1;
  }
  if (kind === 'weekly_opus') {
    return 2;
  }
  return 3;
}

function resolveActiveProviderSlotId(
  targetProv: string,
  activeAgentId: string,
  pinnedSlotIdRaw: string,
  accountSlots: ProviderAccountSlotDto[],
  activeFailovers: ConversationFailoverStateDto[]
): string | null {
  const pinnedClean = pinnedSlotIdRaw.trim();
  if (pinnedClean.length > 0) {
    return normalizeMobileAccountSlotId(pinnedClean);
  }
  if (activeAgentId.length > 0) {
    for (let i = 0; i < activeFailovers.length; i += 1) {
      const fo = activeFailovers[i];
      if (
        fo.agent_id === activeAgentId &&
        fo.status !== 'idle' &&
        canonicalTelemetryProvider(fo.provider) === targetProv &&
        fo.current_slot_id !== undefined &&
        fo.current_slot_id !== null &&
        fo.current_slot_id.trim().length > 0
      ) {
        return normalizeMobileAccountSlotId(fo.current_slot_id);
      }
    }
  }
  let sysDefaultSlot: string | null = null;
  let firstSlot: string | null = null;
  for (let i = 0; i < accountSlots.length; i += 1) {
    const slot = accountSlots[i];
    if (canonicalTelemetryProvider(slot.provider) !== targetProv) {
      continue;
    }
    const norm = normalizeMobileAccountSlotId(slot.slot_id);
    if (firstSlot === null) {
      firstSlot = norm;
    }
    if (slot.is_default) {
      return norm;
    }
    if ((slot.is_system_default === true || norm.length === 0) && sysDefaultSlot === null) {
      sysDefaultSlot = norm;
    }
  }
  return sysDefaultSlot !== null ? sysDefaultSlot : firstSlot;
}

function extractResetDurationText(countdownText: string): string {
  const trimmed = countdownText.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const lower = trimmed.toLowerCase();
  if (lower === 'resets soon') {
    return '<1m';
  }
  if (lower.startsWith('resets in ')) {
    return trimmed.substring(10).trim();
  }
  if (lower.startsWith('resets ')) {
    return trimmed.substring(7).trim();
  }
  return trimmed;
}

function pickPrimaryQuotaWindows(
  quotas: ProviderQuotaDto[],
  activeProvider: string,
  activeModel: string,
  activeAgentId: string,
  pinnedSlotIdRaw: string,
  accountSlots: ProviderAccountSlotDto[],
  activeFailovers: ConversationFailoverStateDto[]
): TelemetryQuotaPair {
  const targetProv = canonicalTelemetryProvider(activeProvider);
  if (quotas.length === 0 || targetProv.length === 0) {
    return { items: [], providerLabel: '' };
  }
  const partitioned = projectMobileQuotas(quotas, []);
  const activeList = partitioned.active;
  if (activeList.length === 0) {
    return { items: [], providerLabel: '' };
  }

  // Strictly filter to the active session's provider (never fall back to another provider's quota).
  const sameProvider: MobileProviderQuotaVm[] = [];
  for (let i = 0; i < activeList.length; i += 1) {
    const q = activeList[i];
    if (canonicalTelemetryProvider(q.provider) === targetProv) {
      sameProvider.push(q);
    }
  }
  if (sameProvider.length === 0) {
    return { items: [], providerLabel: '' };
  }

  // Pick the exact active account slot:
  // 1) Active failover slot -> 2) Conversation pinned `labels['orbit.account_slot_id']`
  // -> 3) Provider default `account_slot` -> 4) Default quota snapshot (only when no slot is known).
  const activeSlotId = resolveActiveProviderSlotId(
    targetProv,
    activeAgentId,
    pinnedSlotIdRaw,
    accountSlots,
    activeFailovers
  );
  let chosen: MobileProviderQuotaVm | null = null;
  if (activeSlotId !== null) {
    for (let i = 0; i < sameProvider.length; i += 1) {
      if (sameProvider[i].normalizedSlotId === activeSlotId) {
        chosen = sameProvider[i];
        break;
      }
    }
    // Never silently display a DIFFERENT account's quota when the active slot is known.
    if (chosen === null) {
      return { items: [], providerLabel: '' };
    }
  } else {
    for (let i = 0; i < sameProvider.length; i += 1) {
      if (sameProvider[i].isDefaultSlot) {
        chosen = sameProvider[i];
        break;
      }
    }
    if (chosen === null) {
      chosen = sameProvider[0];
    }
  }

  // For Antigravity, match the active model's quota pool (`Claude & GPT` vs `Gemini`, default Gemini).
  const isAntigravity = targetProv === 'antigravity';
  const modelLower = activeModel.trim().toLowerCase();
  const isClaudeOrGptModel =
    isAntigravity &&
    (modelLower.indexOf('claude') >= 0 ||
      modelLower.indexOf('opus') >= 0 ||
      modelLower.indexOf('sonnet') >= 0 ||
      modelLower.indexOf('haiku') >= 0 ||
      modelLower.indexOf('gpt') >= 0);
  const candidates: MobileQuotaWindowVm[] = [];
  for (let g = 0; g < chosen.windowGroups.length; g += 1) {
    const grp = chosen.windowGroups[g];
    if (isAntigravity) {
      const headingLower = grp.groupHeading.trim().toLowerCase();
      if (headingLower.length > 0) {
        if (isClaudeOrGptModel) {
          if (headingLower.indexOf('gemini') >= 0) {
            continue;
          }
        } else if (headingLower.indexOf('gemini') < 0) {
          continue;
        }
      }
    }
    for (let w = 0; w < grp.windows.length; w += 1) {
      const win = grp.windows[w];
      if (!win.isUnknown && isSubscriptionQuotaWindowKind(win.kind)) {
        candidates.push(win);
      }
    }
  }
  if (candidates.length === 0) {
    return { items: [], providerLabel: chosen.providerLabel };
  }

  candidates.sort((a: MobileQuotaWindowVm, b: MobileQuotaWindowVm): number => {
    return resolveQuotaWindowPriority(a.kind) - resolveQuotaWindowPriority(b.kind);
  });

  // Deduplicate by 5h / weekly bucket so each provider shows at most one 5h card + one weekly card.
  const picked: TelemetryQuotaCardItem[] = [];
  let hasFiveHour = false;
  let hasWeekly = false;
  for (let i = 0; i < candidates.length && picked.length < 2; i += 1) {
    const win = candidates[i];
    if (win.kind === 'five_hour') {
      if (hasFiveHour) {
        continue;
      }
      hasFiveHour = true;
    } else if (win.kind === 'weekly' || win.kind === 'weekly_opus') {
      if (hasWeekly) {
        continue;
      }
      hasWeekly = true;
    }
    picked.push({ key: win.key, window: win });
  }
  return {
    items: picked,
    providerLabel: chosen.providerLabel
  };
}

function summarizeSessionTokens(usage: SessionUsageDto | null): TelemetrySessionTokensSummary {
  if (usage === null) {
    return {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      totalTokens: 0,
      cacheHitPercent: 0,
      hasAny: false
    };
  }
  const input = typeof usage.input_tokens === 'number' && Number.isFinite(usage.input_tokens)
    ? Math.max(0, usage.input_tokens)
    : 0;
  const output = typeof usage.output_tokens === 'number' && Number.isFinite(usage.output_tokens)
    ? Math.max(0, usage.output_tokens)
    : 0;
  const cacheRead = typeof usage.cache_read_tokens === 'number' && Number.isFinite(usage.cache_read_tokens)
    ? Math.max(0, usage.cache_read_tokens)
    : 0;
  const total = input + output + cacheRead;
  const denom = input + cacheRead;
  const cacheHitPct = denom > 0 ? Math.max(0, Math.min(100, Math.round((cacheRead / denom) * 100))) : 0;
  return {
    inputTokens: input,
    outputTokens: output,
    cacheReadTokens: cacheRead,
    totalTokens: total,
    cacheHitPercent: cacheHitPct,
    hasAny: total > 0
  };
}

/**
 * Calm, native Orbit telemetry popover anchored to the Header top-right action button.
 * Surfaces live Context Window occupancy + inline Compact action, active Provider Quota windows
 * (e.g. 5h + 7d remaining), and cumulative Session Token usage with cache hit rate.
 */
@ComponentV2
export struct OrbitSessionTelemetryPopover {
  @Param hasActiveConversation: boolean = false;
  @Param isInPaSession: boolean = false;
  @Event onDismiss: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  @Computed
  get occupancy(): ContextOccupancyBreakdownDto | null {
    if (!this.hasActiveConversation || this.isInPaSession) {
      return null;
    }
    return resolveActiveContextOccupancy(this.store);
  }

  @Computed
  get occupancyPercent(): number {
    return resolveOccupancyPercent(this.occupancy);
  }

  @Computed
  get occupancyLevel(): ContextOccupancyLevel {
    return resolveOccupancyLevel(this.occupancy);
  }

  @Computed
  get freeContextTokens(): number {
    return resolveOccupancyFreeTokens(this.occupancy);
  }

  @Computed
  get topContextSegments(): ContextOccupancySegmentDto[] {
    const segs = resolveOccupancyVisibleSegments(this.occupancy);
    if (segs.length <= 1) {
      return segs;
    }
    const sorted: ContextOccupancySegmentDto[] = segs.slice().sort(
      (a: ContextOccupancySegmentDto, b: ContextOccupancySegmentDto): number => b.tokens - a.tokens
    );
    return sorted.slice(0, 2);
  }

  @Computed
  get activeQuotaPair(): TelemetryQuotaPair {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return { items: [], providerLabel: '' };
    }
    const hostId = this.store.selectedHostId;
    const detail = hostId.length > 0 ? this.store.hostDetailFor(hostId) : null;
    const quotas: ProviderQuotaDto[] = detail !== null ? detail.quotas : [];
    const accountSlots: ProviderAccountSlotDto[] =
      detail !== null && detail.account_slots !== undefined ? detail.account_slots : [];
    const activeFailovers: ConversationFailoverStateDto[] =
      detail !== null && detail.active_failovers !== undefined ? detail.active_failovers : [];
    const curAgent = this.store.currentAgent;
    const activeProv = curAgent !== null ? curAgent.provider : this.store.composerProvider;
    const activeModel =
      curAgent !== null && curAgent.model !== null && curAgent.model !== undefined
        ? curAgent.model
        : this.store.composerModel;
    const activeAgentId = curAgent !== null ? curAgent.agent_id : '';
    const pinnedSlotId =
      curAgent !== null && curAgent.labels !== undefined
        ? (curAgent.labels['orbit.account_slot_id'] ?? '')
        : '';
    return pickPrimaryQuotaWindows(
      quotas,
      activeProv,
      activeModel,
      activeAgentId,
      pinnedSlotId,
      accountSlots,
      activeFailovers
    );
  }

  @Computed
  get sessionTokens(): TelemetrySessionTokensSummary {
    if (!this.hasActiveConversation) {
      return summarizeSessionTokens(null);
    }
    return summarizeSessionTokens(this.store.activeSessionUsage);
  }

  @Computed
  get showContextCard(): boolean {
    return this.hasActiveConversation && !this.isInPaSession;
  }

  @Computed
  get popoverWidthVp(): number {
    return Math.min(304, Math.max(264, this.store.windowWidthVp - 32));
  }

  private contextAccentColor(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgPrimary;
  }

  private contextPercentColor(): ResourceColor {
    if (this.occupancyLevel === 'critical') {
      return ORBIT_COLOR.statusDanger;
    }
    if (this.occupancyLevel === 'warning') {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgMuted;
  }

  private quotaValueColor(remainingPct: number): ResourceColor {
    if (remainingPct <= 10) {
      return ORBIT_COLOR.statusDanger;
    }
    if (remainingPct <= 25) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.fgPrimary;
  }

  private quotaBarColor(remainingPct: number): ResourceColor {
    if (remainingPct <= 10) {
      return ORBIT_COLOR.statusDanger;
    }
    if (remainingPct <= 25) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.statusDirect;
  }

  private quotaWindowTitle(item: TelemetryQuotaCardItem): ResourceStr {
    const win = item.window;
    if (win.kind === 'five_hour') {
      return $r('app.string.settings_usage_window_five_hour');
    }
    if (win.kind === 'weekly') {
      return $r('app.string.settings_usage_window_weekly');
    }
    if (win.kind === 'weekly_opus') {
      return $r('app.string.settings_usage_window_weekly_opus');
    }
    return win.fallbackLabel;
  }

  private quotaResetLabel(win: MobileQuotaWindowVm): ResourceStr {
    const duration = extractResetDurationText(win.countdownText);
    if (duration.length === 0) {
      return '—';
    }
    return $r('app.string.telemetry_quota_resets_in', duration);
  }

  private segmentRatioPercent(seg: ContextOccupancySegmentDto): number {
    const occ = this.occupancy;
    if (occ === null || occ.context_window_tokens <= 0) {
      return 0;
    }
    return Math.max(0, Math.min(100, (seg.tokens / occ.context_window_tokens) * 100));
  }

  @Builder
  private renderContextWindowCard(): void {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Header: Title + Inline Compact Pill
      Row({ space: OrbitTokens.SPACE_SM }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.context_occupancy_title'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
            .maxLines(1)
          if (this.store.contextOccupancyBusy) {
            OrbitSpinner({ spinnerSize: 11, tone: 'muted' })
          }
        }
        .alignItems(VerticalAlign.Center)
        .layoutWeight(1)

        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.arrow_down_and_line_horizontal_and_arrow_up'))
              .fontSize(11)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.occupancyLevel === 'critical'
                  ? ORBIT_COLOR.statusDanger
                  : ORBIT_COLOR.iconPrimary
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
            Text(
              this.store.compactContextBusy
                ? $r('app.string.context_occupancy_compacting')
                : $r('app.string.telemetry_compact_short')
            )
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.occupancyLevel === 'critical'
                  ? ORBIT_COLOR.statusDanger
                  : ORBIT_COLOR.fgPrimary
              )
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)
        }
        .constraintSize({ minHeight: 24 })
        .padding({ left: 10, right: 10, top: 2, bottom: 2 })
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .enabled(!this.store.compactContextBusy)
        .opacity(this.store.compactContextBusy ? 0.5 : 1)
        .onClick((): void => {
          if (!this.store.compactContextBusy) {
            this.onDismiss();
            this.store.triggerHapticPreset('selection');
            void this.store.compactActiveAgentContext(
              this.store.selectedHostId,
              this.store.selectedAgentId
            );
          }
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.occupancy !== null) {
        // Hero Ratio + Used %
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: 2 }) {
            Text(formatCompactTokens(this.occupancy.total_used_tokens))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontFeature('"tnum" 1')
              .fontColor(ORBIT_COLOR.fgPrimary)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
            Text(` / ${formatCompactTokens(this.occupancy.context_window_tokens)}`)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Bottom)
          .layoutWeight(1)

          Text($r('app.string.telemetry_used_pct', `${this.occupancyPercent}%`))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontFeature('"tnum" 1')
            .fontColor(this.contextPercentColor())
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .flexShrink(0)
        }
        .width('100%')
        .alignItems(VerticalAlign.Bottom)

        // Progress Bar (segmented when top breakdown segments exist, else unified used bar)
        Row({ space: 2 }) {
          if (this.topContextSegments.length >= 2) {
            Row()
              .width(`${this.segmentRatioPercent(this.topContextSegments[0]).toFixed(1)}%`)
              .height('100%')
              .borderRadius(3)
              .backgroundColor(this.contextAccentColor())
            Row()
              .width(`${this.segmentRatioPercent(this.topContextSegments[1]).toFixed(1)}%`)
              .height('100%')
              .borderRadius(3)
              .backgroundColor(this.contextAccentColor())
              .opacity(0.45)
          } else {
            Row()
              .width(`${this.occupancyPercent}%`)
              .height('100%')
              .borderRadius(3)
              .backgroundColor(this.contextAccentColor())
          }
        }
        .width('100%')
        .height(5)
        .borderRadius(2.5)
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .clip(true)

        // Legend + Remaining Free Tokens
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: 8 }) {
            if (this.topContextSegments.length > 0) {
              Row({ space: 4 }) {
                Row()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor(this.contextAccentColor())
                  .flexShrink(0)
                Text(resolveOccupancySegmentLabel(this.topContextSegments[0]))
                  .fontSize(11)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                Text(formatCompactTokens(this.topContextSegments[0].tokens))
                  .fontSize(11)
                  .fontFamily(OrbitTokens.FAMILY_MONO)
                  .fontFeature('"tnum" 1')
                  .fontColor(ORBIT_COLOR.fgSecondary)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
            }
            if (this.topContextSegments.length > 1) {
              Row({ space: 4 }) {
                Row()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor(this.contextAccentColor())
                  .opacity(0.45)
                  .flexShrink(0)
                Text(resolveOccupancySegmentLabel(this.topContextSegments[1]))
                  .fontSize(11)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
                Text(formatCompactTokens(this.topContextSegments[1].tokens))
                  .fontSize(11)
                  .fontFamily(OrbitTokens.FAMILY_MONO)
                  .fontFeature('"tnum" 1')
                  .fontColor(ORBIT_COLOR.fgSecondary)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
            }
          }
          .layoutWeight(1)
          .clip(true)

          Text(
            $r(
              'app.string.telemetry_remaining_tokens',
              formatCompactTokens(this.freeContextTokens)
            )
          )
            .fontSize(11)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontFeature('"tnum" 1')
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .flexShrink(0)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Text(
          this.store.contextOccupancyBusy
            ? $r('app.string.context_occupancy_loading')
            : $r('app.string.context_occupancy_unavailable')
        )
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .maxLines(1)
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_SM,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(10)
    .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
    .hoverEffect(HoverEffect.Highlight)
    .onClick((): void => {
      this.onDismiss();
      this.store.openContextOccupancySheet();
    })
  }

  @Builder
  private renderQuotaWindowCard(item: TelemetryQuotaCardItem): void {
    Column({ space: 6 }) {
      // Top Row: Window Name + Used %
      Row({ space: 4 }) {
        Text(this.quotaWindowTitle(item))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Hero Remaining % + Used %
      Row({ space: 5 }) {
        Text(`${item.window.remainingPercentRounded}%`)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontFeature('"tnum" 1')
          .fontColor(this.quotaValueColor(item.window.remainingPercent))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .flexShrink(0)

        Text(
          $r(
            'app.string.telemetry_used_pct',
            `${Math.max(0, 100 - item.window.remainingPercentRounded)}%`
          )
        )
          .fontSize(11)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontFeature('"tnum" 1')
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)

      // Remaining Progress Track
      Row() {
        Row()
          .width(`${item.window.remainingPercentClamped}%`)
          .height('100%')
          .borderRadius(2)
          .backgroundColor(this.quotaBarColor(item.window.remainingPercent))
      }
      .width('100%')
      .height(4)
      .borderRadius(2)
      .backgroundColor(ORBIT_COLOR.subtleSurface)
      .clip(true)

      // Reset Countdown
      Text(this.quotaResetLabel(item.window))
        .fontSize(11)
        .fontColor(ORBIT_COLOR.fgMuted)
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .layoutWeight(1)
  }

  @Builder
  private renderSessionTokensCard(): void {
    Column({ space: OrbitTokens.SPACE_SM }) {
      // Header Row: Title + Total + Cache Hit
      Row({ space: 6 }) {
        Text($r('app.string.telemetry_session_tokens_title'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          .maxLines(1)
          .layoutWeight(1)

        Text(formatCompactTokens(this.sessionTokens.totalTokens))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontFeature('"tnum" 1')
          .fontColor(ORBIT_COLOR.fgPrimary)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .flexShrink(0)

        if (this.sessionTokens.cacheReadTokens > 0) {
          Text($r('app.string.telemetry_cache_hit_badge', `${this.sessionTokens.cacheHitPercent}%`))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(ORBIT_COLOR.statusDirect)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .flexShrink(0)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 3-Column Input / Output / Cache Read
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text($r('app.string.telemetry_tokens_input'))
            .fontSize(11)
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
          Text(formatCompactTokens(this.sessionTokens.inputTokens))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontFeature('"tnum" 1')
            .fontColor(ORBIT_COLOR.fgPrimary)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Column({ space: 2 }) {
          Text($r('app.string.telemetry_tokens_output'))
            .fontSize(11)
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
          Text(formatCompactTokens(this.sessionTokens.outputTokens))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontFeature('"tnum" 1')
            .fontColor(ORBIT_COLOR.fgPrimary)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Column({ space: 2 }) {
          Text($r('app.string.telemetry_tokens_cache_read'))
            .fontSize(11)
            .fontColor(ORBIT_COLOR.fgMuted)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
          Text(formatCompactTokens(this.sessionTokens.cacheReadTokens))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontFeature('"tnum" 1')
            .fontColor(ORBIT_COLOR.fgPrimary)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.showContextCard) {
        this.renderContextWindowCard()
      }

      if (this.activeQuotaPair.items.length > 0) {
        if (this.showContextCard) {
          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(ORBIT_COLOR.hairline)
            .margin({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
        }

        Row({ space: OrbitTokens.SPACE_MD }) {
          ForEach(
            this.activeQuotaPair.items,
            (item: TelemetryQuotaCardItem): void => {
              this.renderQuotaWindowCard(item)
            },
            (item: TelemetryQuotaCardItem): string => item.key
          )
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
      }

      if (this.sessionTokens.hasAny) {
        if (this.showContextCard || this.activeQuotaPair.items.length > 0) {
          Divider()
            .strokeWidth(OrbitTokens.HAIRLINE)
            .color(ORBIT_COLOR.hairline)
            .margin({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
        }

        this.renderSessionTokensCard()
      }

      if (
        !this.showContextCard &&
        this.activeQuotaPair.items.length === 0 &&
        !this.sessionTokens.hasAny
      ) {
        Text($r('app.string.telemetry_empty_state'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
          .width('100%')
          .textAlign(TextAlign.Center)
      }
    }
    .width(this.popoverWidthVp)
    .padding({
      left: OrbitTokens.MENU_CONTAINER_PADDING,
      right: OrbitTokens.MENU_CONTAINER_PADDING,
      top: OrbitTokens.SPACE_MD,
      bottom: OrbitTokens.SPACE_MD
    })
  }
}
