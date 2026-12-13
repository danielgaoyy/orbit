import { LengthMetrics } from '@kit.ArkUI';
import {
  HostCardDto,
  PersonalRouterConfigDto,
  ProviderModelSpecDto,
  RouterHostCapabilitiesDto,
  formatProviderLabel
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInteractiveRowBg,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import { OrbitSpinner } from '../common/OrbitCommonControls';
import { OrbitProviderBrandIcon } from '../composer/ModelPickerSheet';
import {
  mergePersonalAgentSetupConfig,
  normalizePersonalRouterConfig,
  selectRecommendedRouterHost
} from './PersonalAgentBriefingModel';

@ComponentV2
export struct PersonalAgentSetupCard {
  @Local private discovering: boolean = false;
  @Local private loadingHostConfig: boolean = false;
  @Local private activating: boolean = false;
  @Local private selectedHostId: string = '';
  @Local private selectedProvider: string = '';
  @Local private selectedModel: string = '';
  @Local private errorText: string = '';
  @Local private showConfigLoadError: boolean = false;
  @Local private userEditedProvider: boolean = false;
  @Local private userEditedModel: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private configFetchSeq: number = 0;
  private submitSelectionSeq: number = 0;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.discoverCandidates();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.configFetchSeq += 1;
    this.submitSelectionSeq += 1;
  }

  private discoverCandidates(): void {
    this.discovering = true;
    this.errorText = '';
    this.showConfigLoadError = false;
    this.store.refreshRouterAndMesh().then((): void => {
      if (this.disposed) {
        return;
      }
      this.syncDefaultSelections();
      if (this.selectedHostId.length > 0) {
        this.loadExistingConfigForHost(this.selectedHostId);
      }
    }).catch((err: Object): void => {
      if (this.disposed) {
        return;
      }
      this.errorText = (err as Error).message || '';
    }).finally((): void => {
      if (!this.disposed) {
        this.discovering = false;
      }
    });
  }

  private loadExistingConfigForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0 || this.disposed) {
      return;
    }
    this.configFetchSeq += 1;
    const reqSeq = this.configFetchSeq;
    this.loadingHostConfig = true;
    this.showConfigLoadError = false;
    this.store.fetchHostRouterConfig(cleanHost).then((rawCfg: PersonalRouterConfigDto | null): void => {
      if (this.disposed || reqSeq !== this.configFetchSeq || cleanHost !== this.selectedHostId) {
        return;
      }
      if (rawCfg !== null) {
        const cfg = normalizePersonalRouterConfig(rawCfg);
        const providers = this.resolveProvidersForHost(cleanHost);
        if (!this.userEditedProvider && typeof cfg.provider === 'string' && cfg.provider.trim().length > 0) {
          if (providers.length === 0 || providers.indexOf(cfg.provider) >= 0) {
            this.selectedProvider = cfg.provider;
          }
        }
        if (!this.userEditedModel && typeof cfg.model === 'string' && cfg.model.trim().length > 0) {
          this.selectedModel = cfg.model.trim();
        }
        this.syncModelForProvider();
      }
    }).catch((err: Object): void => {
      if (this.disposed || reqSeq !== this.configFetchSeq || cleanHost !== this.selectedHostId) {
        return;
      }
      this.showConfigLoadError = true;
      this.errorText = (err as Error).message || '';
    }).finally((): void => {
      if (!this.disposed && reqSeq === this.configFetchSeq) {
        this.loadingHostConfig = false;
      }
    });
  }

  private syncDefaultSelections(): void {
    const rec = selectRecommendedRouterHost(this.store.routerHosts);
    if (rec !== null && this.selectedHostId.length === 0) {
      this.selectedHostId = rec.host_id;
    } else if (this.selectedHostId.length === 0 && this.store.hosts.length > 0) {
      this.selectedHostId = this.store.selectedHostId.length > 0
        ? this.store.selectedHostId
        : this.store.hosts[0].host_id;
    }
    const providers = this.resolveProvidersForHost(this.selectedHostId);
    if (providers.length > 0 && providers.indexOf(this.selectedProvider) < 0) {
      this.selectedProvider = providers[0];
    } else if (this.selectedProvider.length === 0) {
      this.selectedProvider = this.store.composerProvider;
    }
    this.syncModelForProvider();
  }

  private syncModelForProvider(): void {
    const models = this.resolveModelsForProvider(this.selectedHostId, this.selectedProvider);
    if (this.selectedModel.length > 0) {
      let exists = false;
      for (let i = 0; i < models.length; i += 1) {
        if (models[i].id === this.selectedModel) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        this.selectedModel = '';
      }
    }
  }

  @Computed
  get candidateHosts(): RouterHostCapabilitiesDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    if (this.store.routerHosts.length > 0) {
      return this.store.routerHosts;
    }
    const fallback: RouterHostCapabilitiesDto[] = [];
    for (let i = 0; i < this.store.hosts.length; i += 1) {
      const h: HostCardDto = this.store.hosts[i];
      const online = h.connection_state === 'online_direct' || h.connection_state === 'online_relay';
      fallback.push({
        host_id: h.host_id,
        host_name: h.display_name,
        is_local: h.is_local === true,
        online: online,
        hermes_installed: false,
        hermes_has_existing_memory: false,
        hermes_acp_ready: false,
        hermes_gateway_running: false,
        available_providers: h.available_providers.length > 0 ? h.available_providers : ['antigravity', 'claude_code', 'codex'],
        router_enabled: false,
        recommended_score: online ? 50 : 0
      });
    }
    return fallback;
  }

  @Computed
  get selectedCandidate(): RouterHostCapabilitiesDto | null {
    const list = this.candidateHosts;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].host_id === this.selectedHostId) {
        return list[i];
      }
    }
    return list.length > 0 ? list[0] : null;
  }

  private resolveProvidersForHost(hostId: string): string[] {
    const list = this.candidateHosts;
    let cand: RouterHostCapabilitiesDto | null = null;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].host_id === hostId) {
        cand = list[i];
        break;
      }
    }
    if (cand === null && list.length > 0) {
      cand = list[0];
    }
    if (cand !== null && cand.available_providers.length > 0) {
      return cand.available_providers;
    }
    return ['antigravity', 'claude_code', 'codex'];
  }

  @Computed
  get availableProviders(): string[] {
    const cand = this.selectedCandidate;
    if (cand !== null && cand.available_providers.length > 0) {
      return cand.available_providers;
    }
    return ['antigravity', 'claude_code', 'codex'];
  }

  private resolveModelsForProvider(hostId: string, provider: string): ProviderModelSpecDto[] {
    const catalogs = this.store.providerCatalogsForHost(hostId);
    const target = provider.trim().toLowerCase();
    for (let i = 0; i < catalogs.length; i += 1) {
      if (catalogs[i].provider.trim().toLowerCase() === target) {
        return catalogs[i].models;
      }
    }
    return [];
  }

  @Computed
  get visibleModels(): ProviderModelSpecDto[] {
    const _rev = this.store.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return [];
    }
    const all = this.resolveModelsForProvider(this.selectedHostId, this.selectedProvider);
    return all.length > 6 ? all.slice(0, 6) : all;
  }

  private async handleCreateAndEnable(): Promise<void> {
    const target = this.selectedCandidate;
    if (target === null || !target.online || this.activating || this.disposed) {
      return;
    }
    // Freeze the entire user selection at click time so concurrent edits or host switches
    // while awaiting target host config can NEVER cross-write host B's provider/model onto host A.
    const frozenHostId = target.host_id;
    const frozenProvider = this.selectedProvider;
    const frozenModel = this.selectedModel;
    const frozenActiveRouterAgentId = target.active_router_agent_id ?? '';
    this.submitSelectionSeq += 1;
    const reqSubmitSeq = this.submitSelectionSeq;

    this.store.triggerHapticPreset('action');
    this.activating = true;
    this.errorText = '';
    this.showConfigLoadError = false;
    try {
      // Always read & verify target host's latest existing config before writing so we NEVER
      // overwrite another host's existing scope, pre_review_mode, memory, or webhook settings.
      let existingCfg: PersonalRouterConfigDto | null = null;
      try {
        existingCfg = await this.store.fetchHostRouterConfig(frozenHostId);
      } catch (fetchErr) {
        if (this.disposed || reqSubmitSeq !== this.submitSelectionSeq) {
          return;
        }
        this.showConfigLoadError = true;
        this.errorText = (fetchErr as Error).message || '';
        return;
      }
      if (this.disposed || reqSubmitSeq !== this.submitSelectionSeq || this.selectedHostId !== frozenHostId) {
        return;
      }
      if (existingCfg === null) {
        this.showConfigLoadError = true;
        return;
      }
      const nextCfg = mergePersonalAgentSetupConfig(
        frozenProvider,
        frozenModel,
        existingCfg
      );
      const ok = await this.store.saveRouterConfig(frozenHostId, nextCfg, true);
      if (!ok || this.disposed || reqSubmitSeq !== this.submitSelectionSeq) {
        return;
      }
      await this.store.fleetStore.reloadHostAsync(frozenHostId);
      if (this.disposed || reqSubmitSeq !== this.submitSelectionSeq) {
        return;
      }
      this.store.refreshPersonalAgentBriefing(true);
      const createdAgentId = this.store.activeRouterStatus?.config.router_agent_id ??
        this.store.briefing?.personal_agent?.agent_id ??
        frozenActiveRouterAgentId;
      if (createdAgentId.length > 0) {
        this.store.selectAgentOnHost(frozenHostId, createdAgentId, true);
      } else {
        this.store.showPersonalAgentSetup = false;
      }
    } catch (err) {
      if (!this.disposed && reqSubmitSeq === this.submitSelectionSeq) {
        this.errorText = (err as Error).message || '';
      }
    } finally {
      if (!this.disposed && reqSubmitSeq === this.submitSelectionSeq) {
        this.activating = false;
      }
    }
  }

  build() {
    Scroll() {
      Column() {
        Column({ space: OrbitTokens.SPACE_LG }) {
          // Header
          Column({ space: OrbitTokens.SPACE_SM }) {
            Stack({ alignContent: Alignment.Center }) {
              SymbolGlyph($r('sys.symbol.AI_person'))
                .fontSize(20)
                .minFontScale(1)
                .maxFontScale(1)
                .fontWeight(FontWeight.Normal)
                .fontColor([ORBIT_COLOR.iconPrimary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .accessibilityLevel('no')
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .attributeModifier(OrbitTheme.recessedWell(ORBIT_COLOR))

            Text($r('app.string.briefing_setupTitle'))
              .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary, FontWeight.Bold))

            Text($r('app.string.briefing_setupDescription'))
              .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 1. Primary Host picker
          if (this.discovering && this.candidateHosts.length === 0) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              OrbitSpinner({
                spinnerSize: 14,
                tone: 'secondary'
              })
              Text($r('app.string.briefing_setupDiscovering'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .attributeModifier(OrbitTheme.recessedWell(ORBIT_COLOR))
          } else if (this.candidateHosts.length === 0) {
            Text($r('app.string.briefing_setupNoHosts'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted))
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_SM)
              .attributeModifier(OrbitTheme.recessedWell(ORBIT_COLOR))
          } else {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.briefing_setupSelectHost'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))

              ForEach(
                this.candidateHosts,
                (cand: RouterHostCapabilitiesDto): void => {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(OrbitTokens.DOT_SIZE_LG)
                      .height(OrbitTokens.DOT_SIZE_LG)
                      .borderRadius(4)
                      .backgroundColor(
                        cand.online ? ORBIT_COLOR.statusDirect : ORBIT_COLOR.fgMuted
                      )
                      .flexShrink(0)

                    Column({ space: OrbitTokens.SPACE_MICRO }) {
                      Text(cand.host_name)
                        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .ellipsisMode(EllipsisMode.CENTER)
                      Text(
                        cand.is_local
                          ? $r('app.string.briefing_setupTagLocal')
                          : $r('app.string.briefing_setupTagAlwaysOn')
                      )
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    if (this.selectedHostId === cand.host_id) {
                      SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
                        .fontSize(18)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontWeight(FontWeight.Normal)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .flexShrink(0)
                        .accessibilityLevel('no')
                    }
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .attributeModifier(
                    orbitInteractiveRowBg(
                      this.selectedHostId === cand.host_id
                        ? ORBIT_COLOR.subtleSurface
                        : ORBIT_COLOR.recessed,
                      ORBIT_COLOR.headerBtnPressed,
                      !this.activating
                    )
                  )
                  .border({
                    width: this.selectedHostId === cand.host_id ? 1 : OrbitTokens.HAIRLINE,
                    color: this.selectedHostId === cand.host_id
                      ? ORBIT_COLOR.borderStrong
                      : ORBIT_COLOR.hairline
                  })
                  .hoverEffect(this.activating ? HoverEffect.None : HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .accessibilitySelected(this.selectedHostId === cand.host_id)
                  .enabled(!this.activating)
                  .opacity(this.activating ? 0.6 : 1)
                  .onClick((): void => {
                    if (this.activating) {
                      return;
                    }
                    if (this.selectedHostId !== cand.host_id) {
                      this.store.triggerHapticPreset('selection');
                      this.submitSelectionSeq += 1;
                      this.selectedHostId = cand.host_id;
                      this.userEditedProvider = false;
                      this.userEditedModel = false;
                      const providers = this.resolveProvidersForHost(cand.host_id);
                      if (providers.length > 0 && providers.indexOf(this.selectedProvider) < 0) {
                        this.selectedProvider = providers[0];
                      }
                      this.syncModelForProvider();
                      this.loadExistingConfigForHost(cand.host_id);
                    }
                  })
                },
                (cand: RouterHostCapabilitiesDto): string => `pa_setup_host_${cand.host_id}`
              )
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            // 2. Provider picker
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.briefing_setupSelectProvider'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))

              Flex({
                wrap: FlexWrap.Wrap,
                space: {
                  main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                  cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
                }
              }) {
                ForEach(
                  this.availableProviders,
                  (prov: string): void => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        OrbitProviderBrandIcon({
                          provider: prov,
                          iconSize: 13,
                          fallbackIconColor: this.selectedProvider === prov
                            ? ORBIT_COLOR.onAccent
                            : ORBIT_COLOR.iconPrimary
                        })
                          .flexShrink(0)
                        Text(formatProviderLabel(prov))
                          .attributeModifier(
                            orbitTextMeta(
                              this.selectedProvider === prov
                                ? ORBIT_COLOR.onAccent
                                : ORBIT_COLOR.fgPrimary,
                              FontWeight.Medium
                            )
                          )
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ minWidth: 0 })
                          .flexShrink(1)
                      }
                      .constraintSize({ maxWidth: '100%' })
                      .alignItems(VerticalAlign.Center)
                      .clip(true)
                    }
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                    .padding({
                      left: OrbitTokens.SPACE_MD,
                      right: OrbitTokens.SPACE_MD,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .backgroundColor(
                      this.selectedProvider === prov
                        ? ORBIT_COLOR.accentPrimaryFill
                        : ORBIT_COLOR.recessed
                    )
                    .hoverEffect(this.activating ? HoverEffect.None : HoverEffect.Highlight)
                    .accessibilitySelected(this.selectedProvider === prov)
                    .enabled(!this.activating)
                    .opacity(this.activating ? 0.6 : 1)
                    .onClick((): void => {
                      if (this.activating) {
                        return;
                      }
                      this.store.triggerHapticPreset('selection');
                      this.submitSelectionSeq += 1;
                      this.userEditedProvider = true;
                      this.selectedProvider = prov;
                      this.selectedModel = '';
                      this.syncModelForProvider();
                    })
                  },
                  (prov: string): string => `pa_setup_prov_${prov}`
                )
              }
              .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            // 3. Model picker
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.briefing_setupSelectModel'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))

              Flex({
                wrap: FlexWrap.Wrap,
                space: {
                  main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                  cross: LengthMetrics.vp(OrbitTokens.SPACE_SM)
                }
              }) {
                Button({ type: ButtonType.Normal, stateEffect: true }) {
                  Text($r('app.string.briefing_setupDefaultModel'))
                    .attributeModifier(
                      orbitTextMeta(
                        this.selectedModel.length === 0
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.fgPrimary,
                        FontWeight.Medium
                      )
                    )
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .borderRadius(OrbitTokens.RADIUS_SM)
                .backgroundColor(
                  this.selectedModel.length === 0
                    ? ORBIT_COLOR.accentPrimaryFill
                    : ORBIT_COLOR.recessed
                )
                .hoverEffect(this.activating ? HoverEffect.None : HoverEffect.Highlight)
                .accessibilitySelected(this.selectedModel.length === 0)
                .enabled(!this.activating)
                .opacity(this.activating ? 0.6 : 1)
                .onClick((): void => {
                  if (this.activating) {
                    return;
                  }
                  this.store.triggerHapticPreset('selection');
                  this.submitSelectionSeq += 1;
                  this.userEditedModel = true;
                  this.selectedModel = '';
                })

                ForEach(
                  this.visibleModels,
                  (spec: ProviderModelSpecDto): void => {
                    Button({ type: ButtonType.Normal, stateEffect: true }) {
                      Text(spec.label)
                        .attributeModifier(
                          orbitTextMeta(
                            this.selectedModel === spec.id
                              ? ORBIT_COLOR.onAccent
                              : ORBIT_COLOR.fgPrimary,
                            FontWeight.Medium
                          )
                        )
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                    .padding({
                      left: OrbitTokens.SPACE_MD,
                      right: OrbitTokens.SPACE_MD,
                      top: OrbitTokens.SPACE_SM,
                      bottom: OrbitTokens.SPACE_SM
                    })
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .backgroundColor(
                      this.selectedModel === spec.id
                        ? ORBIT_COLOR.accentPrimaryFill
                        : ORBIT_COLOR.recessed
                    )
                    .hoverEffect(this.activating ? HoverEffect.None : HoverEffect.Highlight)
                    .accessibilitySelected(this.selectedModel === spec.id)
                    .enabled(!this.activating)
                    .opacity(this.activating ? 0.6 : 1)
                    .onClick((): void => {
                      if (this.activating) {
                        return;
                      }
                      this.store.triggerHapticPreset('selection');
                      this.submitSelectionSeq += 1;
                      this.userEditedModel = true;
                      this.selectedModel = spec.id;
                    })
                  },
                  (spec: ProviderModelSpecDto): string => `pa_setup_model_${spec.id}`
                )
              }
              .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          if (this.showConfigLoadError) {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.briefing_setupLoadConfigFailed'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Medium))
                .width('100%')
              if (this.errorText.length > 0) {
                Text(this.errorText)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                  .width('100%')
              }
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_SM)
            .borderRadius(OrbitTokens.RADIUS_SM)
            .backgroundColor(ORBIT_COLOR.statusDangerSoft)
          } else if (this.errorText.length > 0) {
            Text(this.errorText)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
              .width('100%')
              .padding(OrbitTokens.SPACE_SM)
              .borderRadius(OrbitTokens.RADIUS_SM)
              .backgroundColor(ORBIT_COLOR.statusDangerSoft)
          }

          // Primary + Secondary Actions
          Column({ space: OrbitTokens.SPACE_SM }) {
            Button(
              this.activating
                ? $r('app.string.briefing_setupEnabling')
                : $r('app.string.briefing_setupCreateOneClick'),
              { type: ButtonType.Normal, stateEffect: true }
            )
              .attributeModifier(
                orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .hoverEffect(HoverEffect.Highlight)
              .enabled(
                !this.discovering &&
                !this.loadingHostConfig &&
                !this.activating &&
                this.selectedCandidate?.online === true
              )
              .onClick((): void => {
                this.handleCreateAndEnable();
              })

            Button($r('app.string.briefing_setupCustomSettings'), { type: ButtonType.Normal, stateEffect: true })
              .attributeModifier(
                orbitButtonSubhead(ORBIT_COLOR.fgSecondary, Color.Transparent)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .hoverEffect(HoverEffect.Highlight)
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                this.store.openRouterMeshSheet();
              })
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxWidth: 460 })
        .padding(OrbitTokens.SPACE_LG)
        .borderRadius(OrbitTokens.RADIUS_XXL)
        .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding({
        left: Math.max(OrbitTokens.SPACE_LG, this.store.safeLeftVp),
        right: Math.max(OrbitTokens.SPACE_LG, this.store.safeRightVp),
        top: OrbitTokens.SPACE_XL,
        bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
      })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .backgroundColor(ORBIT_COLOR.canvas)
  }
}
