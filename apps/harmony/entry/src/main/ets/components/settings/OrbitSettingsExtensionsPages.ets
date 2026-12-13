import { LengthMetrics } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  ExternalMcpServerRecordDto,
  ManagedSkillRecordDto,
  SandboxPolicyDto,
  basenameOfPath,
  nonBlankPath
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonMeta,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitSectionHeader, OrbitSpinner } from '../common/OrbitCommonControls';
import {
  OrbitMcpRowBinding,
  OrbitMemoryCwdOptionBinding,
  OrbitMemoryRowBinding,
  OrbitPluginRowBinding,
  OrbitPullRefreshController,
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  applySettledMcpToggle,
  applySettledMemoryConfirm,
  applySettledMemoryDelete,
  applySettledPluginToggle,
  canSettleMcpRowWrite,
  canSettleMemoryRowWrite,
  canSettlePluginRowWrite,
  createMemoryCwdOptionBinding,
  createSettingsControlBinding,
  isMcpRowBindingActive,
  isMemoryCwdOptionBindingActive,
  isMemoryRowBindingActive,
  isPluginRowBindingActive,
  isSettingsControlBindingActive,
  resolveEffectiveMemoryCwd,
  resolveHostScopedExtensionCwdPure,
  resolveSettingsDetailSafeLeftVp,
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';

/**
 * Collects exact (untrimmed) registered/discovered project directories belonging exclusively
 * to `targetHost`. NEVER falls back to another host's `activeCwd`.
 */
function collectHostProjectCwds(store: OrbitHarmonyStore, targetHost: string): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  const addExact = (raw: string): void => {
    const exact = nonBlankPath(raw);
    if (exact.length > 0 && exact !== '~' && !seen.has(exact)) {
      seen.add(exact);
      out.push(exact);
    }
  };
  if (targetHost.length === 0) {
    return out;
  }
  addExact(store.getActiveCwdForHost(targetHost));
  for (let i = 0; i < store.projects.length; i++) {
    const proj = store.projects[i];
    if (proj.host_id === targetHost) {
      for (let j = 0; j < proj.directories.length; j++) {
        addExact(proj.directories[j]);
      }
    }
  }
  const detail = store.hostDetailFor(targetHost);
  if (detail !== null) {
    for (let i = 0; i < detail.workspaces.length; i++) {
      addExact(detail.workspaces[i].cwd);
    }
    for (let i = 0; i < detail.discovered_projects.length; i++) {
      addExact(detail.discovered_projects[i].path);
    }
    for (let i = 0; i < detail.agents.length; i++) {
      addExact(detail.agents[i].cwd);
    }
  }
  return out;
}

/**
 * Resolves the exact (untrimmed) project `cwd` strictly scoped to `targetHost` for MCP & Skills.
 * Reads ONLY `targetHost`'s own active directory (`store.getActiveCwdForHost(targetHost)`) and
 * `targetHost`'s registered/discovered directories — NEVER inherits another host's `activeCwd`,
 * degrading to `null` (host-only query) when `targetHost` has no directories.
 */
function resolveHostScopedExtensionCwd(
  store: OrbitHarmonyStore,
  targetHost: string,
  includeProjectScope: boolean,
  explicitSelection: string
): string | null {
  return resolveHostScopedExtensionCwdPure(
    targetHost,
    targetHost,
    store.getActiveCwdForHost(targetHost),
    collectHostProjectCwds(store, targetHost),
    includeProjectScope,
    explicitSelection
  );
}

function mcpScopeLabel(scope: string): ResourceStr {
  if (scope === 'project') {
    return $r('app.string.settings_rule_scope_project');
  }
  if (scope === 'host') {
    return $r('app.string.settings_rule_scope_host');
  }
  return scope;
}

@ComponentV2
export struct OrbitSettingsMcpPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private serverBindings: OrbitMcpRowBinding[] = [];
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private includeProjectScope: boolean = true;
  @Local private selectedProjectCwd: string = '';
  @Local private togglingIds: string[] = [];
  @Local private loadedListSeq: number = 0;
  @Local private loadedHostId: string = '';
  @Local private loadedScopeKey: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private isPageActive: boolean = false;
  private nextLoadSeq: number = 0;
  private mutationEpoch: number = 0;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  @Computed
  get hostProjectCwds(): string[] {
    const _rev =
      this.store.projects.length +
      this.store.fleetStore.hostDetailRevision +
      this.store.fleetStore.fleetRevision;
    const _activeCwdLen = this.store.activeCwd.length;
    if (_rev < 0 || _activeCwdLen < 0) {
      return [];
    }
    return collectHostProjectCwds(this.store, this.resolvedHostId());
  }

  @Computed
  get memoizedProjectCwd(): string | null {
    const target = this.resolvedHostId();
    return resolveHostScopedExtensionCwdPure(
      target,
      target,
      this.store.getActiveCwdForHost(target),
      this.hostProjectCwds,
      this.includeProjectScope,
      this.selectedProjectCwd
    );
  }

  @Computed
  get memoizedScopeKey(): string {
    return this.memoizedProjectCwd ?? '__host__';
  }

  @Computed
  get mcpScopeBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        'mcp_scope'
      )
    ];
  }

  @Computed
  get togglingIdSet(): Set<string> {
    const out: Set<string> = new Set<string>();
    for (let i = 0; i < this.togglingIds.length; i++) {
      out.add(this.togglingIds[i]);
    }
    return out;
  }

  @Computed
  get isLoadedBatchActionable(): boolean {
    return (
      this.isPageActive &&
      this.visibleEpoch > 0 &&
      this.loadedListSeq > 0 &&
      this.loadedHostId.length > 0 &&
      this.loadedHostId === this.resolvedHostId() &&
      this.loadedScopeKey === this.memoizedScopeKey
    );
  }

  private resolvedProjectCwd(): string | null {
    return resolveHostScopedExtensionCwd(
      this.store,
      this.resolvedHostId(),
      this.includeProjectScope,
      this.selectedProjectCwd
    );
  }

  private currentScopeKey(): string {
    return this.resolvedProjectCwd() ?? '__host__';
  }

  private clearLoadedServersState(): void {
    this.serverBindings = [];
    this.loadedListSeq = 0;
    this.loadedHostId = '';
    this.loadedScopeKey = '';
    this.togglingIds = [];
  }

  private isMcpBindingActionable(binding: OrbitMcpRowBinding): boolean {
    return isMcpRowBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.currentScopeKey(),
      this.serverBindings
    );
  }

  private canSettleMcpBinding(binding: OrbitMcpRowBinding): boolean {
    return canSettleMcpRowWrite(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.loadedHostId,
      this.loadedScopeKey,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.currentScopeKey()
    );
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.isPageActive = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.loadServers();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.isPageActive = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.clearLoadedServersState();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), '__reset__');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.clearLoadedServersState();
    this.selectedProjectCwd = '';
    this.errorText = '';
    this.loading = false;
    if (this.pageMounted && this.pageVisible) {
      void this.loadServers();
    }
  }

  private async loadServers(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const targetHost = this.resolvedHostId();
    const targetCwd = this.resolvedProjectCwd();
    const scopeKey = targetCwd ?? '__host__';
    const capturedGlobalHostEpoch = this.store.hostSelectionEpoch;
    const capturedRootEpoch = this.rootEpoch;
    const capturedVisibleEpoch = this.visibleEpoch;
    const scopeChanged =
      this.loadedListSeq === 0 ||
      this.loadedHostId !== targetHost ||
      this.loadedScopeKey !== scopeKey;
    if (scopeChanged) {
      this.clearLoadedServersState();
    }
    const capturedMutationEpoch = this.mutationEpoch;
    const token = this.guard.beginLoad(
      targetHost,
      scopeKey,
      capturedGlobalHostEpoch,
      capturedRootEpoch
    );
    if (targetHost.length === 0) {
      this.loading = false;
      this.clearLoadedServersState();
      this.errorText = '';
      return;
    }
    this.loading = true;
    this.errorText = '';
    const res = await this.store.listExternalMcpServersScoped(targetHost, targetCwd);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    if (this.mutationEpoch !== capturedMutationEpoch) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.nextLoadSeq += 1;
      const batchSeq = this.nextLoadSeq;
      const nextBindings: OrbitMcpRowBinding[] = [];
      for (let i = 0; i < res.data.length; i++) {
        nextBindings.push({
          loadSeq: batchSeq,
          hostId: targetHost,
          hostSelectionEpoch: capturedGlobalHostEpoch,
          rootEpoch: capturedRootEpoch,
          visibleEpoch: capturedVisibleEpoch,
          scopeKey: scopeKey,
          requestCwd: targetCwd,
          server: res.data[i]
        });
      }
      this.loadedListSeq = batchSeq;
      this.loadedHostId = targetHost;
      this.loadedScopeKey = scopeKey;
      this.serverBindings = nextBindings;
      this.errorText = '';
    } else {
      if (this.loadedHostId !== targetHost || this.loadedScopeKey !== scopeKey) {
        this.clearLoadedServersState();
      }
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::${this.currentScopeKey()}::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadServers();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private isToggling(id: string): boolean {
    return this.togglingIds.includes(id);
  }

  private setToggling(id: string, busy: boolean): void {
    const next: string[] = [];
    for (let i = 0; i < this.togglingIds.length; i++) {
      if (this.togglingIds[i] !== id) {
        next.push(this.togglingIds[i]);
      }
    }
    if (busy) {
      next.push(id);
    }
    this.togglingIds = next;
  }

  private toggleServer(binding: OrbitMcpRowBinding, nextEnabled: boolean): void {
    if (this.isToggling(binding.server.id) || !this.isMcpBindingActionable(binding)) {
      return;
    }
    this.mutationEpoch += 1;
    const writeToken = this.guard.beginItemWrite(
      binding.hostId,
      binding.scopeKey,
      binding.server.id,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.setToggling(binding.server.id, true);
    this.errorText = '';
    this.store
      .toggleExternalMcpServerScoped(binding.hostId, binding.server.id, nextEnabled, binding.requestCwd)
      .then((res) => {
        if (!this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
          return;
        }
        if (!this.canSettleMcpBinding(binding)) {
          this.setToggling(binding.server.id, false);
          return;
        }
        this.setToggling(binding.server.id, false);
        if (res.ok) {
          this.mutationEpoch += 1;
          this.store.triggerHapticPreset('selection');
          this.serverBindings = applySettledMcpToggle(this.serverBindings, binding.server.id, nextEnabled);
        } else {
          this.store.triggerHapticPreset('warning');
          this.errorText = res.errorDetail;
          this.loadServers();
        }
      })
      .catch((_err: Object): void => {
        if (this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
          this.setToggling(binding.server.id, false);
          this.store.triggerHapticPreset('warning');
        }
      });
  }

  private transportSummary(server: ExternalMcpServerRecordDto): string {
    if (server.transport.kind === 'stdio') {
      const cmd = server.transport.command ?? '';
      const args = server.transport.args !== undefined ? server.transport.args.join(' ') : '';
      return args.length > 0 ? `${cmd} ${args}` : cmd;
    }
    return server.transport.url ?? server.transport.kind;
  }

  private isMcpControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      binding.scopeKey
    );
  }

  private toggleIncludeProjectScope(binding: OrbitSettingsControlBinding): void {
    if (!this.isMcpControlActive(binding)) {
      return;
    }
    this.includeProjectScope = !this.includeProjectScope;
    this.clearLoadedServersState();
    this.errorText = '';
    this.store.triggerHapticPreset('selection');
    void this.loadServers();
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          ListItem() {
            Row({ space: OrbitTokens.SPACE_SM }) {
              ForEach(
                this.mcpScopeBindings,
                (binding: OrbitSettingsControlBinding): void => {
                  Button(
                    this.includeProjectScope
                      ? $r('app.string.settings_ext_scope_project')
                      : $r('app.string.settings_ext_scope_host'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                    )
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .accessibilityDescription($r('app.string.settings_ext_scope_toggle_a11y'))
                    .onClick((): void => {
                      this.toggleIncludeProjectScope(binding);
                    })
                },
                (binding: OrbitSettingsControlBinding): string => `mcp_scope_${binding.renderKey}`
              )
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.loading && this.serverBindings.length === 0) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.errorText.length > 0) {
              ListItem() {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.serverBindings.length === 0) {
              ListItem() {
                Text($r('app.string.settings_mcp_empty'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              ListItemGroup() {
                Repeat<OrbitMcpRowBinding>(this.serverBindings)
                  .each((ri: RepeatItem<OrbitMcpRowBinding>): void => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Column({ space: 4 }) {
                          Row({ space: 6 }) {
                            Text(ri.item.server.name)
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .wordBreak(WordBreak.BREAK_ALL)
                              .constraintSize({ minWidth: 0 })
                              .flexShrink(1)
                            Text(mcpScopeLabel(ri.item.server.scope))
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
                              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                              .backgroundColor(ORBIT_COLOR.subtleSurface)
                              .borderRadius(OrbitTokens.RADIUS_SM)
                          }
                          .width('100%')
                          .justifyContent(FlexAlign.Start)
                          .alignItems(VerticalAlign.Center)
                          .clip(true)

                          Text(this.transportSummary(ri.item.server))
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .ellipsisMode(EllipsisMode.CENTER)
                            .width('100%')

                          if (ri.item.server.last_probe !== undefined && ri.item.server.last_probe !== null) {
                            Text(
                              ri.item.server.last_probe.ok
                                ? $r(
                                  'app.string.settings_mcp_probe_ok',
                                  ri.item.server.last_probe.tools.length,
                                  ri.item.server.last_probe.latency_ms
                                )
                                : (ri.item.server.last_probe.error ?? $r('app.string.common_actionFailed'))
                            )
                              .attributeModifier(
                                orbitTextMeta(
                                  ri.item.server.last_probe.ok
                                    ? ORBIT_COLOR.statusDirect
                                    : ORBIT_COLOR.statusWarning
                                )
                              )
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(2)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        Toggle({ type: ToggleType.Switch, isOn: ri.item.server.enabled })
                          .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                          .switchPointColor(orbitSwitchPointColor(ri.item.server.enabled))
                          .enabled(
                            !this.togglingIdSet.has(ri.item.server.id) &&
                            this.isLoadedBatchActionable &&
                            ri.item.loadSeq === this.loadedListSeq &&
                            ri.item.visibleEpoch === this.visibleEpoch
                          )
                          .accessibilityText(ri.item.server.name)
                          .onChange((val: boolean): void => {
                            if (val !== ri.item.server.enabled) {
                              this.toggleServer(ri.item, val);
                            }
                          })
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(VerticalAlign.Center)
                    }
                  })
                  .key((binding: OrbitMcpRowBinding): string =>
                    `${binding.loadSeq}::${binding.visibleEpoch}::${binding.server.id}`
                  )
                  .virtualScroll({ totalCount: this.serverBindings.length })
              }
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: ORBIT_COLOR.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })
            }
          }
        }
        .width('100%')
        .height('100%')
        .cachedCount(6)
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_mcp'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      this.isPageActive = this.pageMounted;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
        this.togglingIds = [];
        void this.loadServers();
      }
    })
    .onHidden((): void => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.isPageActive = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.clearLoadedServersState();
      this.loading = false;
    })
  }
}

@ComponentV2
export struct OrbitSettingsSkillsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private skills: ManagedSkillRecordDto[] = [];
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private includeProjectScope: boolean = true;
  @Local private selectedProjectCwd: string = '';
  @Local private visibleEpoch: number = 1;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  private resolvedProjectCwd(): string | null {
    return resolveHostScopedExtensionCwd(
      this.store,
      this.resolvedHostId(),
      this.includeProjectScope,
      this.selectedProjectCwd
    );
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.loadSkills();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), '__reset__');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.skills = [];
    this.selectedProjectCwd = '';
    this.errorText = '';
    this.loading = false;
    if (this.pageMounted && this.pageVisible) {
      void this.loadSkills();
    }
  }

  private async loadSkills(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const targetHost = this.resolvedHostId();
    const targetCwd = this.resolvedProjectCwd();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      targetHost,
      targetCwd ?? '__host__',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    if (targetHost.length === 0) {
      this.loading = false;
      this.skills = [];
      return;
    }
    this.loading = true;
    this.errorText = '';
    const res = await this.store.listManagedSkillsScoped(targetHost, targetCwd);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    if (res.ok && res.data !== null) {
      this.skills = res.data;
      this.errorText = '';
    } else {
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::${this.resolvedProjectCwd() ?? '__host__'}::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadSkills();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  @Computed
  get skillsScopeBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        'skills_scope'
      )
    ];
  }

  private isSkillsControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      binding.scopeKey
    );
  }

  private toggleSkillsProjectScope(binding: OrbitSettingsControlBinding): void {
    if (!this.isSkillsControlActive(binding)) {
      return;
    }
    this.includeProjectScope = !this.includeProjectScope;
    this.skills = [];
    this.errorText = '';
    this.store.triggerHapticPreset('selection');
    void this.loadSkills();
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          ListItem() {
            Flex({
              wrap: FlexWrap.Wrap,
              alignItems: ItemAlign.Center,
              space: {
                main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
              }
            }) {
              Text($r('app.string.settings_readonly_badge'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .borderRadius(OrbitTokens.RADIUS_SM)

              ForEach(
                this.skillsScopeBindings,
                (binding: OrbitSettingsControlBinding): void => {
                  Button(
                    this.includeProjectScope
                      ? $r('app.string.settings_ext_scope_project')
                      : $r('app.string.settings_ext_scope_host'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                    )
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .accessibilityDescription($r('app.string.settings_ext_scope_toggle_a11y'))
                    .onClick((): void => {
                      this.toggleSkillsProjectScope(binding);
                    })
                },
                (binding: OrbitSettingsControlBinding): string => `skills_scope_${binding.renderKey}`
              )
            }
            .width('100%')
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.loading && this.skills.length === 0) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.errorText.length > 0) {
              ListItem() {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.skills.length === 0) {
              ListItem() {
                Text($r('app.string.settings_skills_empty'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              ListItemGroup() {
                Repeat<ManagedSkillRecordDto>(this.skills)
                  .each((ri: RepeatItem<ManagedSkillRecordDto>): void => {
                    ListItem() {
                      Column({ space: 4 }) {
                        Row({ space: 6 }) {
                          Text(ri.item.name)
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)

                          Text(
                            ri.item.source === 'antigravity_user'
                              ? 'Antigravity'
                              : (ri.item.source === 'codex_user'
                                ? 'Codex'
                                : (ri.item.source === 'claude_user'
                                  ? 'Claude'
                                  : (ri.item.source === 'project'
                                    ? $r('app.string.settings_rule_scope_project')
                                    : ri.item.source)))
                          )
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .flexShrink(0)
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .backgroundColor(ORBIT_COLOR.subtleSurface)
                            .borderRadius(OrbitTokens.RADIUS_SM)
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Center)

                        if (ri.item.description.length > 0) {
                          Text(ri.item.description)
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(3)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }

                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text(`/${ri.item.slug}`)
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)
                          Text($r('app.string.settings_skills_tokens', ri.item.approx_tokens))
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                            .fontFeature('"tnum" 1')
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .flexShrink(0)
                          Text(
                            ri.item.enabled
                              ? $r('app.string.settings_state_enabled')
                              : $r('app.string.settings_state_off')
                          )
                            .attributeModifier(
                              orbitTextMeta(
                                ri.item.enabled
                                  ? ORBIT_COLOR.statusDirect
                                  : ORBIT_COLOR.fgMuted
                              )
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .flexShrink(0)
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Center)
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(HorizontalAlign.Start)
                      .accessibilityGroup(true)
                    }
                  })
                  .key((skill: ManagedSkillRecordDto): string => `skill_${skill.id}`)
                  .virtualScroll({ totalCount: this.skills.length })
              }
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: ORBIT_COLOR.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })
            }
          }
        }
        .width('100%')
        .height('100%')
        .cachedCount(6)
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_skills'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown(() => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
        void this.loadSkills();
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loading = false;
    })
  }
}

@ComponentV2
export struct OrbitSettingsMemoryPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private selectedCwd: string = '';
  @Local private memoryBindings: OrbitMemoryRowBinding[] = [];
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private busyMemoryIds: string[] = [];
  @Local private loadedListSeq: number = 0;
  @Local private loadedHostId: string = '';
  @Local private loadedScopeKey: string = '';
  @Local private loadedRequestCwd: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private isPageActive: boolean = false;
  private nextLoadSeq: number = 0;
  private mutationEpoch: number = 0;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  private currentRequestCwd(): string {
    return nonBlankPath(this.selectedCwd);
  }

  private currentScopeKey(): string {
    return `${this.resolvedHostId()}\u0000${this.currentRequestCwd()}`;
  }

  private availableProjectCwds(): string[] {
    return collectHostProjectCwds(this.store, this.resolvedHostId());
  }

  @Computed
  get memoizedAvailableCwds(): string[] {
    const _rev =
      this.store.projects.length +
      this.store.fleetStore.hostDetailRevision +
      this.store.fleetStore.fleetRevision;
    const _activeCwdLen = this.store.activeCwd.length;
    if (_rev < 0 || _activeCwdLen < 0) {
      return [];
    }
    return collectHostProjectCwds(this.store, this.resolvedHostId());
  }

  @Computed
  get memoizedBoundProjectCwds(): OrbitMemoryCwdOptionBinding[] {
    const cwds = this.memoizedAvailableCwds;
    const targetHost = this.resolvedHostId();
    const hostEpoch = this.store.hostSelectionEpoch;
    const rEpoch = this.rootEpoch;
    const vEpoch = this.visibleEpoch;
    const out: OrbitMemoryCwdOptionBinding[] = [];
    for (let i = 0; i < cwds.length; i++) {
      out.push(createMemoryCwdOptionBinding(targetHost, hostEpoch, rEpoch, vEpoch, cwds[i]));
    }
    return out;
  }

  @Computed
  get busyMemoryIdSet(): Set<string> {
    const out: Set<string> = new Set<string>();
    for (let i = 0; i < this.busyMemoryIds.length; i++) {
      out.add(this.busyMemoryIds[i]);
    }
    return out;
  }

  @Computed
  get isLoadedBatchActionable(): boolean {
    const liveHost = this.resolvedHostId();
    const liveCwd = this.currentRequestCwd();
    return (
      this.isPageActive &&
      this.visibleEpoch > 0 &&
      this.loadedListSeq > 0 &&
      liveHost.length > 0 &&
      liveCwd.length > 0 &&
      this.loadedHostId === liveHost &&
      this.loadedRequestCwd === liveCwd &&
      this.loadedScopeKey === `${liveHost}\u0000${liveCwd}`
    );
  }

  private selectMemoryCwd(option: OrbitMemoryCwdOptionBinding): void {
    if (
      !isMemoryCwdOptionBindingActive(
        option,
        this.pageMounted,
        this.pageVisible,
        this.visibleEpoch,
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.availableProjectCwds()
      )
    ) {
      return;
    }
    if (this.selectedCwd !== option.rawCwd) {
      this.selectedCwd = option.rawCwd;
      this.clearLoadedMemoriesState();
      this.errorText = '';
      this.store.triggerHapticPreset('selection');
      void this.loadMemories();
    }
  }

  private isMemoryBusy(memoryId: string): boolean {
    return this.busyMemoryIds.includes(memoryId);
  }

  private setMemoryBusy(memoryId: string, busy: boolean): void {
    const next: string[] = [];
    for (let i = 0; i < this.busyMemoryIds.length; i++) {
      if (this.busyMemoryIds[i] !== memoryId) {
        next.push(this.busyMemoryIds[i]);
      }
    }
    if (busy) {
      next.push(memoryId);
    }
    this.busyMemoryIds = next;
  }

  private clearLoadedMemoriesState(): void {
    this.guard.cancelDeleteConfirm();
    this.memoryBindings = [];
    this.loadedListSeq = 0;
    this.loadedHostId = '';
    this.loadedScopeKey = '';
    this.loadedRequestCwd = '';
    this.busyMemoryIds = [];
  }

  private isBindingActionable(binding: OrbitMemoryRowBinding): boolean {
    return isMemoryRowBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.currentScopeKey(),
      this.currentRequestCwd(),
      this.memoryBindings
    );
  }

  private canSettleMemoryBinding(binding: OrbitMemoryRowBinding): boolean {
    return canSettleMemoryRowWrite(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.loadedHostId,
      this.loadedScopeKey,
      this.loadedRequestCwd,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.currentScopeKey(),
      this.currentRequestCwd()
    );
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.isPageActive = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.pickInitialCwdAndLoad();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.isPageActive = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.clearLoadedMemoriesState();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), '__reset__');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.clearLoadedMemoriesState();
    this.errorText = '';
    this.loading = false;
    this.selectedCwd = '';
    if (this.pageMounted && this.pageVisible) {
      void this.pickInitialCwdAndLoad();
    }
  }

  private async pickInitialCwdAndLoad(): Promise<void> {
    this.selectedCwd = resolveEffectiveMemoryCwd(this.selectedCwd, this.availableProjectCwds());
    await this.loadMemories();
  }

  private async loadMemories(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const targetHost = this.resolvedHostId();
    // Preserve exact POSIX path including trailing spaces, slashes, or backslashes (never `.trim()`).
    const targetCwd = this.currentRequestCwd();
    const scopeKey = `${targetHost}\u0000${targetCwd}`;
    const capturedGlobalHostEpoch = this.store.hostSelectionEpoch;
    const capturedRootEpoch = this.rootEpoch;
    const capturedVisibleEpoch = this.visibleEpoch;
    const scopeChanged =
      this.loadedListSeq === 0 ||
      this.loadedHostId !== targetHost ||
      this.loadedScopeKey !== scopeKey ||
      this.loadedRequestCwd !== targetCwd;
    if (scopeChanged) {
      this.clearLoadedMemoriesState();
    }
    const capturedMutationEpoch = this.mutationEpoch;
    const token = this.guard.beginLoad(
      targetHost,
      scopeKey,
      capturedGlobalHostEpoch,
      capturedRootEpoch
    );
    if (targetHost.length === 0 || targetCwd.length === 0) {
      this.loading = false;
      this.clearLoadedMemoriesState();
      this.errorText = '';
      return;
    }
    this.loading = true;
    this.errorText = '';
    const res = await this.store.listProjectMemoriesScoped(targetHost, targetCwd, 100);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    if (this.mutationEpoch !== capturedMutationEpoch) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.nextLoadSeq += 1;
      const batchSeq = this.nextLoadSeq;
      const nextBindings: OrbitMemoryRowBinding[] = [];
      for (let i = 0; i < res.data.length; i++) {
        nextBindings.push({
          loadSeq: batchSeq,
          hostId: targetHost,
          hostSelectionEpoch: capturedGlobalHostEpoch,
          rootEpoch: capturedRootEpoch,
          visibleEpoch: capturedVisibleEpoch,
          scopeKey: scopeKey,
          requestCwd: targetCwd,
          item: res.data[i]
        });
      }
      this.loadedListSeq = batchSeq;
      this.loadedHostId = targetHost;
      this.loadedScopeKey = scopeKey;
      this.loadedRequestCwd = targetCwd;
      this.memoryBindings = nextBindings;
      this.errorText = '';
    } else {
      if (
        this.loadedHostId !== targetHost ||
        this.loadedScopeKey !== scopeKey ||
        this.loadedRequestCwd !== targetCwd
      ) {
        this.clearLoadedMemoriesState();
      }
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.currentScopeKey()}::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.pickInitialCwdAndLoad();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private confirmMemory(binding: OrbitMemoryRowBinding): void {
    if (this.isMemoryBusy(binding.item.id) || !this.isBindingActionable(binding)) {
      return;
    }
    this.mutationEpoch += 1;
    const writeToken = this.guard.beginItemWrite(
      binding.hostId,
      binding.scopeKey,
      binding.item.id,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.setMemoryBusy(binding.item.id, true);
    this.errorText = '';
    this.store.confirmProjectMemoryScoped(binding.hostId, binding.item.id, binding.requestCwd).then((res) => {
      if (!this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
        return;
      }
      if (!this.canSettleMemoryBinding(binding)) {
        this.setMemoryBusy(binding.item.id, false);
        return;
      }
      this.setMemoryBusy(binding.item.id, false);
      if (res.ok) {
        this.mutationEpoch += 1;
        this.store.triggerHapticPreset('success');
        this.memoryBindings = applySettledMemoryConfirm(this.memoryBindings, binding.item.id, Date.now());
      } else {
        this.store.triggerHapticPreset('warning');
        this.errorText = res.errorDetail;
      }
    }).catch((_err: Object): void => {
      if (this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
        this.setMemoryBusy(binding.item.id, false);
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private promptDeleteMemory(binding: OrbitMemoryRowBinding): void {
    if (this.isMemoryBusy(binding.item.id) || !this.isBindingActionable(binding)) {
      return;
    }
    // Freeze the complete immutable row binding context BEFORE displaying the dialog.
    // Both dialog copy (`binding.item.title`) and RPC target (`binding.hostId`, `binding.item.id`,
    // `binding.requestCwd`) come exclusively from this verified binding.
    const snap = this.guard.freezeDeleteConfirm(
      binding.hostId,
      binding.scopeKey,
      binding.requestCwd,
      binding.item.id,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_memory_delete_title'),
      message: $r('app.string.settings_memory_delete_message', binding.item.title),
      autoCancel: true,
      cancel: () => {
        this.guard.cancelDeleteConfirm();
      },
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {
          this.guard.cancelDeleteConfirm();
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          const liveHost = this.resolvedHostId();
          const liveCwd = this.currentRequestCwd();
          const liveScopeKey = `${liveHost}\u0000${liveCwd}`;
          // Strict pre-RPC validation against BOTH immutable row binding AND delete dialog snapshot.
          if (
            !this.isBindingActionable(binding) ||
            !this.guard.isDeleteConfirmValid(
              snap,
              liveHost,
              liveScopeKey,
              liveCwd,
              this.store.hostSelectionEpoch,
              this.rootEpoch
            ) ||
            this.isMemoryBusy(binding.item.id)
          ) {
            return;
          }
          this.mutationEpoch += 1;
          const writeToken = this.guard.beginItemWrite(
            binding.hostId,
            binding.scopeKey,
            binding.item.id,
            binding.hostSelectionEpoch,
            binding.rootEpoch
          );
          this.setMemoryBusy(binding.item.id, true);
          this.errorText = '';
          this.store.deleteProjectMemoryScoped(binding.hostId, binding.item.id, binding.requestCwd).then((res) => {
            if (!this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
              return;
            }
            if (!this.canSettleMemoryBinding(binding)) {
              this.setMemoryBusy(binding.item.id, false);
              return;
            }
            this.setMemoryBusy(binding.item.id, false);
            if (res.ok) {
              this.mutationEpoch += 1;
              this.store.triggerHapticPreset('warning');
              this.memoryBindings = applySettledMemoryDelete(this.memoryBindings, binding.item.id);
            } else {
              this.store.triggerHapticPreset('warning');
              this.errorText = res.errorDetail;
            }
          }).catch((_err: Object): void => {
            if (this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
              this.setMemoryBusy(binding.item.id, false);
              this.store.triggerHapticPreset('warning');
            }
          });
        }
      }
    });
  }

  private statusBadgeResource(status: string): Resource {
    if (status === 'confirmed') {
      return $r('app.string.settings_memory_status_confirmed');
    }
    if (status === 'needs_revalidation') {
      return $r('app.string.settings_memory_status_recheck');
    }
    return $r('app.string.settings_memory_status_hypothesis');
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          // Project CWD picker chips
          ListItem() {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.settings_memory_workspace_label'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')

              if (this.memoizedBoundProjectCwds.length > 0) {
                Scroll() {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    ForEach(
                      this.memoizedBoundProjectCwds,
                      (option: OrbitMemoryCwdOptionBinding): void => {
                        Button(basenameOfPath(option.rawCwd) || option.rawCwd, {
                          type: ButtonType.Capsule,
                          stateEffect: true
                        })
                          .attributeModifier(
                            orbitButtonMeta(
                              this.selectedCwd === option.rawCwd
                                ? ORBIT_COLOR.onAccent
                                : ORBIT_COLOR.fgSecondary,
                              this.selectedCwd === option.rawCwd
                                ? ORBIT_COLOR.accentPrimaryFill
                                : ORBIT_COLOR.subtleSurface
                            )
                          )
                          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                          .accessibilityText(option.rawCwd)
                          .accessibilitySelected(this.selectedCwd === option.rawCwd)
                          .onClick((): void => {
                            this.selectMemoryCwd(option);
                          })
                      },
                      (option: OrbitMemoryCwdOptionBinding): string => `mem_cwd_${option.renderKey}`
                    )
                  }
                }
                .align(Alignment.Start)
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .width('100%')
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.selectedCwd.length === 0) {
            ListItem() {
              Text($r('app.string.settings_memory_no_workspace'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.loading && this.memoryBindings.length === 0) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.errorText.length > 0) {
              ListItem() {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.memoryBindings.length === 0) {
              ListItem() {
                Text($r('app.string.settings_memory_empty'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              ListItemGroup() {
                Repeat<OrbitMemoryRowBinding>(this.memoryBindings)
                  .each((ri: RepeatItem<OrbitMemoryRowBinding>): void => {
                    ListItem() {
                      Column({ space: OrbitTokens.SPACE_SM }) {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text(ri.item.item.title)
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)

                          Text(this.statusBadgeResource(ri.item.item.status))
                            .attributeModifier(
                              orbitTextMeta(
                                ri.item.item.status === 'confirmed'
                                  ? ORBIT_COLOR.statusDirect
                                  : ORBIT_COLOR.statusWarning
                              )
                            )
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .flexShrink(0)
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .backgroundColor(ORBIT_COLOR.subtleSurface)
                            .borderRadius(OrbitTokens.RADIUS_SM)
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Top)

                        Text(ri.item.item.content)
                          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                          .width('100%')

                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text(ri.item.item.category)
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)
                          if (ri.item.item.status !== 'confirmed') {
                            Button($r('app.string.action_confirm'), { type: ButtonType.Capsule, stateEffect: true })
                              .attributeModifier(
                                orbitButtonMeta(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                              )
                              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                              .flexShrink(0)
                              .enabled(
                                !this.busyMemoryIdSet.has(ri.item.item.id) &&
                                this.isLoadedBatchActionable &&
                                ri.item.loadSeq === this.loadedListSeq &&
                                ri.item.visibleEpoch === this.visibleEpoch
                              )
                              .accessibilityText($r('app.string.settings_memory_confirm_a11y'))
                              .accessibilityDescription(ri.item.item.title)
                              .onClick((): void => {
                                this.confirmMemory(ri.item);
                              })
                          }
                          Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.subtleSurface)
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                            .flexShrink(0)
                            .enabled(
                              !this.busyMemoryIdSet.has(ri.item.item.id) &&
                              this.isLoadedBatchActionable &&
                              ri.item.loadSeq === this.loadedListSeq &&
                              ri.item.visibleEpoch === this.visibleEpoch
                            )
                            .accessibilityText($r('app.string.settings_memory_delete_a11y'))
                            .accessibilityDescription(ri.item.item.title)
                            .onClick((): void => {
                              this.promptDeleteMemory(ri.item);
                            })
                        }
                        .width('100%')
                        .alignItems(VerticalAlign.Center)
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(HorizontalAlign.Start)
                    }
                  })
                  .key((binding: OrbitMemoryRowBinding): string =>
                    `${binding.loadSeq}::${binding.visibleEpoch}::${binding.item.id}`
                  )
                  .virtualScroll({ totalCount: this.memoryBindings.length })
              }
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: ORBIT_COLOR.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })
            }
          }
        }
        .width('100%')
        .height('100%')
        .cachedCount(6)
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_memory'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      this.isPageActive = this.pageMounted;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
        this.busyMemoryIds = [];
        void this.pickInitialCwdAndLoad();
      }
    })
    .onHidden((): void => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.isPageActive = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.clearLoadedMemoriesState();
      this.loading = false;
    })
  }
}

@ComponentV2
export struct OrbitSettingsPluginsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private pluginBindings: OrbitPluginRowBinding[] = [];
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private togglingIds: string[] = [];
  @Local private loadedListSeq: number = 0;
  @Local private loadedHostId: string = '';
  @Local private visibleEpoch: number = 1;
  @Local private isPageActive: boolean = false;
  private nextLoadSeq: number = 0;
  private mutationEpoch: number = 0;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  @Computed
  get togglingIdSet(): Set<string> {
    const out: Set<string> = new Set<string>();
    for (let i = 0; i < this.togglingIds.length; i++) {
      out.add(this.togglingIds[i]);
    }
    return out;
  }

  @Computed
  get isLoadedBatchActionable(): boolean {
    const liveHost = this.resolvedHostId();
    return (
      this.isPageActive &&
      this.visibleEpoch > 0 &&
      this.loadedListSeq > 0 &&
      liveHost.length > 0 &&
      this.loadedHostId === liveHost
    );
  }

  private clearLoadedPluginsState(): void {
    this.pluginBindings = [];
    this.loadedListSeq = 0;
    this.loadedHostId = '';
    this.togglingIds = [];
  }

  private isPluginBindingActionable(binding: OrbitPluginRowBinding): boolean {
    return isPluginRowBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.pluginBindings
    );
  }

  private canSettlePluginBinding(binding: OrbitPluginRowBinding): boolean {
    return canSettlePluginRowWrite(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.loadedListSeq,
      this.loadedHostId,
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.isPageActive = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.loadPlugins();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.isPageActive = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.clearLoadedPluginsState();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), '__reset__');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.clearLoadedPluginsState();
    this.errorText = '';
    this.loading = false;
    if (this.pageMounted && this.pageVisible) {
      void this.loadPlugins();
    }
  }

  private async loadPlugins(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const targetHost = this.resolvedHostId();
    const capturedGlobalHostEpoch = this.store.hostSelectionEpoch;
    const capturedRootEpoch = this.rootEpoch;
    const capturedVisibleEpoch = this.visibleEpoch;
    if (this.loadedListSeq === 0 || this.loadedHostId !== targetHost) {
      this.clearLoadedPluginsState();
    }
    const capturedMutationEpoch = this.mutationEpoch;
    const token = this.guard.beginLoad(
      targetHost,
      'plugins',
      capturedGlobalHostEpoch,
      capturedRootEpoch
    );
    if (targetHost.length === 0) {
      this.loading = false;
      this.clearLoadedPluginsState();
      return;
    }
    this.loading = true;
    this.errorText = '';
    const res = await this.store.listPluginsScoped(targetHost);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    if (this.mutationEpoch !== capturedMutationEpoch) {
      return;
    }
    if (res.ok && res.data !== null) {
      this.nextLoadSeq += 1;
      const batchSeq = this.nextLoadSeq;
      const nextBindings: OrbitPluginRowBinding[] = [];
      for (let i = 0; i < res.data.length; i++) {
        nextBindings.push({
          loadSeq: batchSeq,
          hostId: targetHost,
          hostSelectionEpoch: capturedGlobalHostEpoch,
          rootEpoch: capturedRootEpoch,
          visibleEpoch: capturedVisibleEpoch,
          plugin: res.data[i]
        });
      }
      this.loadedListSeq = batchSeq;
      this.loadedHostId = targetHost;
      this.pluginBindings = nextBindings;
      this.errorText = '';
    } else {
      if (this.loadedHostId !== targetHost) {
        this.clearLoadedPluginsState();
      }
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::plugins::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadPlugins();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private isToggling(pluginId: string): boolean {
    return this.togglingIds.includes(pluginId);
  }

  private setToggling(pluginId: string, busy: boolean): void {
    const next: string[] = [];
    for (let i = 0; i < this.togglingIds.length; i++) {
      if (this.togglingIds[i] !== pluginId) {
        next.push(this.togglingIds[i]);
      }
    }
    if (busy) {
      next.push(pluginId);
    }
    this.togglingIds = next;
  }

  private togglePlugin(binding: OrbitPluginRowBinding, nextEnabled: boolean): void {
    const pluginId = binding.plugin.manifest.id;
    if (this.isToggling(pluginId) || !this.isPluginBindingActionable(binding)) {
      return;
    }
    this.mutationEpoch += 1;
    const writeToken = this.guard.beginItemWrite(
      binding.hostId,
      'plugins',
      pluginId,
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.setToggling(pluginId, true);
    this.errorText = '';
    this.store.setPluginEnabledScoped(binding.hostId, pluginId, nextEnabled).then((res) => {
      if (!this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
        return;
      }
      if (!this.canSettlePluginBinding(binding)) {
        this.setToggling(pluginId, false);
        return;
      }
      this.setToggling(pluginId, false);
      if (res.ok) {
        this.mutationEpoch += 1;
        this.store.triggerHapticPreset('selection');
        this.pluginBindings = applySettledPluginToggle(this.pluginBindings, pluginId, nextEnabled);
      } else {
        this.store.triggerHapticPreset('warning');
        this.errorText = res.errorDetail;
        this.loadPlugins();
      }
    }).catch((_err: Object): void => {
      if (this.guard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)) {
        this.setToggling(pluginId, false);
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.loading && this.pluginBindings.length === 0) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            if (this.errorText.length > 0) {
              ListItem() {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_MD)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_MD)
              }
            }

            if (this.pluginBindings.length === 0) {
              ListItem() {
                Text($r('app.string.settings_plugins_empty'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
                  .backgroundColor(ORBIT_COLOR.listCard)
                  .borderRadius(OrbitTokens.RADIUS_LG)
              }
            } else {
              ListItemGroup() {
                Repeat<OrbitPluginRowBinding>(this.pluginBindings)
                  .each((ri: RepeatItem<OrbitPluginRowBinding>): void => {
                    ListItem() {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Column({ space: 4 }) {
                          Row({ space: 6 }) {
                            Text(ri.item.plugin.manifest.name)
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .wordBreak(WordBreak.BREAK_ALL)
                              .constraintSize({ minWidth: 0 })
                              .flexShrink(1)
                            Text(`v${ri.item.plugin.manifest.version}`)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                              .fontFeature('"tnum" 1')
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(1)
                              .flexShrink(0)
                          }
                          .width('100%')
                          .justifyContent(FlexAlign.Start)
                          .alignItems(VerticalAlign.Center)
                          .clip(true)

                          if (ri.item.plugin.manifest.description.length > 0) {
                            Text(ri.item.plugin.manifest.description)
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(3)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                          }

                          Text(
                            $r(
                              'app.string.settings_plugins_caps_summary',
                              ri.item.plugin.manifest.mcp_ops.length,
                              ri.item.plugin.manifest.capabilities.hook_events.length
                            )
                          )
                            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                            .fontFeature('"tnum" 1')
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        }
                        .alignItems(HorizontalAlign.Start)
                        .layoutWeight(1)

                        Toggle({ type: ToggleType.Switch, isOn: ri.item.plugin.enabled })
                          .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                          .switchPointColor(orbitSwitchPointColor(ri.item.plugin.enabled))
                          .enabled(
                            !this.togglingIdSet.has(ri.item.plugin.manifest.id) &&
                            this.isLoadedBatchActionable &&
                            ri.item.loadSeq === this.loadedListSeq &&
                            ri.item.visibleEpoch === this.visibleEpoch
                          )
                          .accessibilityText(ri.item.plugin.manifest.name)
                          .onChange((val: boolean): void => {
                            if (val !== ri.item.plugin.enabled) {
                              this.togglePlugin(ri.item, val);
                            }
                          })
                      }
                      .width('100%')
                      .padding(OrbitTokens.SPACE_LG)
                      .alignItems(VerticalAlign.Center)
                    }
                  })
                  .key((binding: OrbitPluginRowBinding): string =>
                    `${binding.loadSeq}::${binding.visibleEpoch}::${binding.plugin.manifest.id}`
                  )
                  .virtualScroll({ totalCount: this.pluginBindings.length })
              }
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .clip(true)
              .divider({
                strokeWidth: OrbitTokens.HAIRLINE,
                color: ORBIT_COLOR.hairline,
                startMargin: OrbitTokens.SPACE_LG,
                endMargin: OrbitTokens.SPACE_LG
              })
            }
          }
        }
        .width('100%')
        .height('100%')
        .cachedCount(6)
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_plugins'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      this.isPageActive = this.pageMounted;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
        this.togglingIds = [];
        void this.loadPlugins();
      }
    })
    .onHidden((): void => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.isPageActive = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.clearLoadedPluginsState();
      this.loading = false;
    })
  }
}

@ComponentV2
export struct OrbitSettingsSandboxPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private policy: SandboxPolicyDto | null = null;
  @Local private loaded: boolean = false;
  @Local private loading: boolean = false;
  @Local private isRefreshing: boolean = false;
  @Local private errorText: string = '';
  @Local private visibleEpoch: number = 1;
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guard.setVisible(true);
    void this.loadSandbox();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guard.unmount();
    this.pullRefreshCtrl.unmount();
    this.loading = false;
    this.isRefreshing = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guard.invalidate(this.resolvedHostId(), '__reset__');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.policy = null;
    this.loaded = false;
    this.errorText = '';
    this.loading = false;
    if (this.pageMounted && this.pageVisible) {
      void this.loadSandbox();
    }
  }

  private async loadSandbox(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loading = false;
      return;
    }
    const targetHost = this.resolvedHostId();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guard.beginLoad(
      targetHost,
      'sandbox',
      this.store.hostSelectionEpoch,
      this.rootEpoch
    );
    if (targetHost.length === 0) {
      this.loading = false;
      this.loaded = false;
      this.policy = null;
      return;
    }
    this.loading = true;
    this.errorText = '';
    const res = await this.store.getSandboxConfigScoped(targetHost);
    if (
      !this.pageMounted ||
      !this.pageVisible ||
      capturedVisibleEpoch !== this.visibleEpoch ||
      !this.guard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
    ) {
      return;
    }
    this.loading = false;
    this.loaded = true;
    if (res.ok) {
      this.policy = res.data;
      this.errorText = '';
    } else {
      this.errorText = res.errorDetail;
    }
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::sandbox::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadSandbox();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private sandboxModeResource(mode: string): Resource {
    if (mode === 'off') {
      return $r('app.string.settings_sandbox_mode_off');
    }
    if (mode === 'strict_read_only') {
      return $r('app.string.settings_sandbox_mode_readonly');
    }
    return $r('app.string.settings_sandbox_mode_workspace');
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
        List({ space: OrbitTokens.SPACE_MD }) {
          ListItem() {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.settings_readonly_badge'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .backgroundColor(ORBIT_COLOR.subtleSurface)
                .borderRadius(OrbitTokens.RADIUS_SM)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }

          if (this.resolvedHostId().length === 0) {
            ListItem() {
              Text($r('app.string.settings_no_host_selected'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding(OrbitTokens.SPACE_LG)
                .width('100%')
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.loading && !this.loaded) {
            ListItem() {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitSpinner({ spinnerSize: 14, tone: 'secondary' })
                Text($r('app.string.common_loading'))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_LG)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.errorText.length > 0) {
            ListItem() {
              Text(this.errorText)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else if (this.policy === null) {
            ListItem() {
              Text($r('app.string.settings_sandbox_default_notice'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgSecondary))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
            }
          } else {
            ListItemGroup() {
              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_sandbox_mode_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Text(this.sandboxModeResource(this.policy.mode))
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.accentPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .textAlign(TextAlign.End)
                    .layoutWeight(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
              }

              ListItem() {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text($r('app.string.settings_sandbox_network_label'))
                    .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .flexShrink(0)
                  Text(
                    this.policy.allow_network
                      ? $r('app.string.settings_state_enabled')
                      : $r('app.string.settings_state_off')
                  )
                    .attributeModifier(
                      orbitTextMono(
                        this.policy.allow_network
                          ? ORBIT_COLOR.statusWarning
                          : ORBIT_COLOR.statusDirect
                      )
                    )
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .textAlign(TextAlign.End)
                    .layoutWeight(1)
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
              }
            }
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .clip(true)
            .divider({
              strokeWidth: OrbitTokens.HAIRLINE,
              color: ORBIT_COLOR.hairline,
              startMargin: OrbitTokens.SPACE_LG,
              endMargin: OrbitTokens.SPACE_LG
            })

            if (this.policy.writable_roots.length > 0) {
              ListItem() {
                OrbitSectionHeader({ title: $r('app.string.settings_sandbox_writable_roots') })
              }
              ListItem() {
                Column({ space: 4 }) {
                  ForEach(
                    this.policy.writable_roots,
                    (root: string): void => {
                      Text(root)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .width('100%')
                    },
                    (root: string): string => `wr_${root}`
                  )
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .alignItems(HorizontalAlign.Start)
              }
            }

            if (this.policy.denied_read_paths.length > 0) {
              ListItem() {
                OrbitSectionHeader({ title: $r('app.string.settings_sandbox_denied_reads') })
              }
              ListItem() {
                Column({ space: 4 }) {
                  ForEach(
                    this.policy.denied_read_paths,
                    (denied: string): void => {
                      Text(denied)
                        .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                        .width('100%')
                    },
                    (denied: string): string => `dr_${denied}`
                  )
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_LG)
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_LG)
                .alignItems(HorizontalAlign.Start)
              }
            }
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_MD,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        }
        .pullToRefresh(true)
        .onRefreshing((): void => {
          this.handlePullRefresh();
        })
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_sandbox'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown(() => {
      const wasHidden = this.hasHiddenSinceAppear || !this.pageVisible || !this.guard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guard.setVisible(true);
        void this.loadSandbox();
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loading = false;
    })
  }
}
