import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import {
  OrbitMeshPeerRow,
  PersonalRouterConfigDto,
  RouterHostCapabilitiesDto,
  isHostConnectionConnecting
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitPersonalAgentStore } from '../../model/stores/OrbitPersonalAgentStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSwitchPointColor,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitSectionHeader, OrbitSheetHeader } from '../common/OrbitCommonControls';

@ComponentV2
export struct PersonalRouterMeshSheet {
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private personalAgentStore: OrbitPersonalAgentStore = OrbitHarmonyStore.getInstance().personalAgentStore;
  @Local private selectedRouterHostId: string = '';
  @Local private draftEnabled: boolean = false;
  @Local private draftScope: string = 'global_fleet';
  @Local private draftPreReview: string = 'disabled';
  @Local private draftShareHermes: boolean = true;
  @Local private scopeItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.router_scope_global_fleet') },
    { text: $r('app.string.router_scope_local_only') }
  ]);
  @Local private preReviewItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.router_prereview_off') },
    { text: $r('app.string.router_prereview_medium_risk') },
    { text: $r('app.string.router_prereview_assist') }
  ]);

  @Computed
  get cardSurfaceMod(): OrbitSurfaceModifier {
    return OrbitTheme.raisedCard(this.store.palette);
  }

  @Computed
  get scopeIndex(): number {
    return this.draftScope === 'local_host_only' ? 1 : 0;
  }

  @Computed
  get preReviewIndex(): number {
    if (this.draftPreReview === 'medium_risk_only') {
      return 1;
    }
    if (this.draftPreReview === 'assist_only') {
      return 2;
    }
    return 0;
  }

  aboutToAppear(): void {
    this.syncDraftFromStore();
    this.store.refreshRouterAndMesh();
  }

  @Monitor('personalAgentStore.activeRouterStatus')
  onRouterStatusUpdated(_mon: IMonitor): void {
    this.syncDraftFromStore();
  }

  private syncDraftFromStore(): void {
    const snap = this.store.activeRouterStatus;
    if (snap !== null) {
      this.selectedRouterHostId = snap.host_capabilities.host_id;
      this.draftEnabled = snap.config.enabled;
      this.draftScope = snap.config.scope;
      this.draftPreReview = snap.config.pre_review_mode;
      this.draftShareHermes = snap.config.share_host_hermes_memory;
    } else if (this.store.primaryRouterHostId.length > 0) {
      this.selectedRouterHostId = this.store.primaryRouterHostId;
    } else if (this.store.selectedHostId.length > 0) {
      this.selectedRouterHostId = this.store.selectedHostId;
    }
  }

  private buildUpdatedConfig(): PersonalRouterConfigDto {
    const existing = this.store.activeRouterStatus?.config;
    return {
      enabled: this.draftEnabled,
      router_agent_id: existing !== undefined ? existing.router_agent_id : null,
      provider: existing !== undefined ? existing.provider : this.store.composerProvider,
      acp_agent_id: existing !== undefined ? existing.acp_agent_id : null,
      model: existing !== undefined ? existing.model : null,
      effort: existing !== undefined ? existing.effort : null,
      cwd: existing !== undefined ? existing.cwd : null,
      scope: this.draftScope,
      pre_review_mode: this.draftPreReview,
      share_host_hermes_memory: this.draftShareHermes,
      soul_prompt_override: existing !== undefined ? existing.soul_prompt_override : null,
      external_webhook_url: existing !== undefined ? existing.external_webhook_url : null,
      has_external_webhook_secret: existing !== undefined ? existing.has_external_webhook_secret : false
    };
  }

  private peerStatusColor(status: string): ResourceColor {
    const s = status.toLowerCase();
    if (s === 'connected' || s === 'online' || s === 'online_direct') {
      return this.store.palette.statusDirect;
    }
    if (s === 'online_relay' || s === 'relay') {
      return this.store.palette.statusRelay;
    }
    if (isHostConnectionConnecting(s)) {
      return this.store.palette.statusWarning;
    }
    return this.store.palette.fgMuted;
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.router_mesh_title'),
        subtitle: $r(
          'app.string.router_mesh_subtitle',
          this.store.routerHosts.length,
          this.store.fleetMeshPeers.length
        ),
        onClose: () => {
          this.store.showRouterMeshSheet = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          // 1. Router Candidate Hosts
          OrbitSectionHeader({ title: $r('app.string.router_section_hosts'), isFirst: true })

          if (this.store.routerHosts.length === 0) {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Text($r('app.string.router_no_hosts'))
                .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
              Button($r('app.string.action_refresh'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: 14, right: 14, top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.store.refreshRouterAndMesh();
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(this.cardSurfaceMod)
          } else {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Repeat<RouterHostCapabilitiesDto>(this.store.routerHosts)
                .each((ri: RepeatItem<RouterHostCapabilitiesDto>): void => {
                  Button({ type: ButtonType.Normal, stateEffect: true }) {
                    Row({ space: OrbitTokens.SPACE_SM }) {
                      Row()
                        .width(8)
                        .height(8)
                        .borderRadius(4)
                        .backgroundColor(
                          ri.item.online ? this.store.palette.statusDirect : this.store.palette.fgMuted
                        )

                      Column({ space: 2 }) {
                        Row({ space: OrbitTokens.SPACE_XS }) {
                          Text(ri.item.host_name)
                            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .flexShrink(1)
                          if (ri.item.hermes_installed) {
                            Text($r('app.string.router_agent_ready_badge'))
                              .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
                              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                              .backgroundColor(this.store.palette.accentPrimarySoft)
                              .borderRadius(OrbitTokens.RADIUS_MD)
                              .maxLines(1)
                              .flexShrink(0)
                          }
                        }
                        .alignItems(VerticalAlign.Center)

                        Text(
                          ri.item.recommendation_reason !== undefined && ri.item.recommendation_reason !== null
                            ? ri.item.recommendation_reason
                            : $r(
                              'app.string.router_host_score_summary',
                              ri.item.recommended_score,
                              ri.item.available_providers.join(', ')
                            )
                        )
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      if (this.selectedRouterHostId === ri.item.host_id) {
                        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
                          .fontSize(18)
                          .minFontScale(1)
                          .maxFontScale(1)
                          .fontColor([this.store.palette.accentPrimary])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                          .flexShrink(0)
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(this.cardSurfaceMod)
                  .accessibilitySelected(this.selectedRouterHostId === ri.item.host_id)
                  .onClick((): void => {
                    this.selectedRouterHostId = ri.item.host_id;
                    this.store.triggerHapticPreset('selection');
                    this.store.loadRouterStatusForHost(ri.item.host_id);
                  })
                })
                .key((cand: RouterHostCapabilitiesDto): string => `rcand_${cand.host_id}`)
            }
            .width('100%')
          }

          // 2. Personal Router Policy Editor
          if (this.selectedRouterHostId.length > 0) {
            OrbitSectionHeader({ title: $r('app.string.router_section_config') })

            Column({ space: OrbitTokens.SPACE_MD }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.router_enable_toggle'))
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.draftEnabled })
                  .selectedColor(this.store.palette.accentPrimaryFill)
                  .switchPointColor(orbitSwitchPointColor(this.draftEnabled))
                  .accessibilityText($r('app.string.router_enable_toggle'))
                  .onChange((val: boolean): void => {
                    if (val !== this.draftEnabled) {
                      this.draftEnabled = val;
                      this.store.triggerHapticPreset('selection');
                    }
                  })
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
              .alignItems(VerticalAlign.Center)
              .onClick((): void => {
                this.draftEnabled = !this.draftEnabled;
                this.store.triggerHapticPreset('selection');
              })

              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.router_scope_label'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                CapsuleSegmentButtonV2({
                  items: this.scopeItems,
                  selectedIndex: this.scopeIndex,
                  onItemClicked: (idx: number): void => {
                    const nextScope = idx === 1 ? 'local_host_only' : 'global_fleet';
                    if (this.draftScope !== nextScope) {
                      this.draftScope = nextScope;
                      this.store.triggerHapticPreset('selection');
                    }
                  },
                  itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                  itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                  itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                  itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                  itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                  itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT),
                  itemPadding: {
                    top: LengthMetrics.vp(4),
                    bottom: LengthMetrics.vp(4),
                    start: LengthMetrics.vp(6),
                    end: LengthMetrics.vp(6)
                  }
                })
                  .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)

              Column({ space: OrbitTokens.SPACE_XS }) {
                Text($r('app.string.router_prereview_label'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                CapsuleSegmentButtonV2({
                  items: this.preReviewItems,
                  selectedIndex: this.preReviewIndex,
                  onItemClicked: (idx: number): void => {
                    const nextPolicy = idx === 1
                      ? 'medium_risk_only'
                      : (idx === 2 ? 'assist_only' : 'disabled');
                    if (this.draftPreReview !== nextPolicy) {
                      this.draftPreReview = nextPolicy;
                      this.store.triggerHapticPreset('selection');
                    }
                  },
                  itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                  itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                  itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                  itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                  itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                  itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT),
                  itemPadding: {
                    top: LengthMetrics.vp(4),
                    bottom: LengthMetrics.vp(4),
                    start: LengthMetrics.vp(4),
                    end: LengthMetrics.vp(4)
                  }
                })
                  .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)

              Row({ space: OrbitTokens.SPACE_SM }) {
                Text($r('app.string.router_share_hermes'))
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.draftShareHermes })
                  .selectedColor(this.store.palette.accentPrimaryFill)
                  .switchPointColor(orbitSwitchPointColor(this.draftShareHermes))
                  .accessibilityText($r('app.string.router_share_hermes'))
                  .onChange((val: boolean): void => {
                    if (val !== this.draftShareHermes) {
                      this.draftShareHermes = val;
                      this.store.triggerHapticPreset('selection');
                    }
                  })
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
              .alignItems(VerticalAlign.Center)
              .onClick((): void => {
                this.draftShareHermes = !this.draftShareHermes;
                this.store.triggerHapticPreset('selection');
              })

              Button($r('app.string.router_apply'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM
                })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .enabled(!this.store.routerMeshBusy)
                .onClick((): void => {
                  this.store.saveRouterConfig(
                    this.selectedRouterHostId,
                    this.buildUpdatedConfig(),
                    this.draftEnabled
                  );
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(this.cardSurfaceMod)
          }

          // 3. Fleet Mesh Peers
          OrbitSectionHeader({ title: $r('app.string.router_section_mesh') })

          if (this.store.fleetMeshPeers.length === 0) {
            Column() {
              Text($r('app.string.router_no_mesh_peers'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_MD)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .attributeModifier(this.cardSurfaceMod)
          } else {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Repeat<OrbitMeshPeerRow>(this.store.fleetMeshPeers)
                .each((ri: RepeatItem<OrbitMeshPeerRow>): void => {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Row()
                      .width(8)
                      .height(8)
                      .borderRadius(4)
                      .backgroundColor(this.peerStatusColor(ri.item.peer.status))

                    Column({ space: 2 }) {
                      Text(`${ri.item.owner_host_name} → ${ri.item.peer.label}`)
                        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(`${ri.item.peer.status}${ri.item.peer.hostname ? ` · ${ri.item.peer.hostname}` : ''}`)
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    Toggle({ type: ToggleType.Switch, isOn: ri.item.peer.enabled })
                      .selectedColor(this.store.palette.accentPrimaryFill)
                      .switchPointColor(orbitSwitchPointColor(ri.item.peer.enabled))
                      .onChange((nextOn: boolean): void => {
                        if (nextOn !== ri.item.peer.enabled) {
                          this.store.toggleMeshPeerEnabled(
                            ri.item.owner_host_id,
                            ri.item.peer.registration_id,
                            ri.item.peer.label,
                            nextOn
                          );
                        }
                      })
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .padding(OrbitTokens.SPACE_MD)
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .attributeModifier(this.cardSurfaceMod)
                  .alignItems(VerticalAlign.Center)
                })
                .key((row: OrbitMeshPeerRow): string => `mesh_${row.owner_host_id}_${row.peer.registration_id}`)
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_XL + this.store.safeBottomVp
        })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
