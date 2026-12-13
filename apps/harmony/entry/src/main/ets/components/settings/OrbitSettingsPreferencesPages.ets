import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { PushPreferencesDto, normalizeModeSlug } from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitSectionHeader } from '../common/OrbitCommonControls';
import {
  ORBIT_ACTIVE_TURN_SEND_MODES,
  ORBIT_APPEARANCE_MODES,
  ORBIT_LANGUAGE_MODES,
  OrbitSettingsControlBinding,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveOrbitAppearanceIndex,
  resolveSettingsDetailSafeLeftVp
} from './OrbitSettingsNavModel';

const DEFAULT_PERMISSION_MODES: string[] = ['default', 'auto', 'accept_edits', 'full_access'];
const STEP_DISPLAY_MODES: string[] = ['always_collapsed', 'expand_active', 'always_expanded'];

interface GeneralOptionBinding {
  value: string;
  control: OrbitSettingsControlBinding;
}

@ComponentV2
struct OrbitSettingsSwitchRow {
  @Param @Require label: Resource;
  @Param description: ResourceStr = '';
  @Param @Require isOn: boolean;
  @Param isInteractive: boolean = true;
  @Param isMaster: boolean = false;
  @Event onToggle: (nextVal: boolean) => void = (_nextVal: boolean): void => {};

  private get hasDescription(): boolean {
    return typeof this.description === 'string' ? this.description.length > 0 : true;
  }

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      if (this.hasDescription) {
        Column({ space: 2 }) {
          Text(this.label)
            .attributeModifier(
              orbitTextSubhead(
                this.isInteractive ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
                this.isMaster ? FontWeight.Medium : FontWeight.Normal
              )
            )
            .opacity(this.isInteractive ? 1 : 0.45)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          Text(this.description)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .opacity(this.isInteractive ? 1 : 0.45)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      } else {
        Text(this.label)
          .attributeModifier(
            orbitTextSubhead(
              this.isInteractive ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
              this.isMaster ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .opacity(this.isInteractive ? 1 : 0.45)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .layoutWeight(1)
      }
      Toggle({ type: ToggleType.Switch, isOn: this.isOn })
        .selectedColor(ORBIT_COLOR.accentPrimaryFill)
        .switchPointColor(orbitSwitchPointColor(this.isOn))
        .enabled(this.isInteractive)
        .accessibilityText(this.label)
        .onChange((val: boolean): void => {
          if (val !== this.isOn) {
            this.onToggle(val);
          }
        })
    }
    .width('100%')
    .constraintSize({ minHeight: this.hasDescription ? OrbitTokens.LIST_ROW_TWO_LINE_MIN : OrbitTokens.HIT_MIN })
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_SM
    })
    .alignItems(VerticalAlign.Center)
  }
}

@ComponentV2
export struct OrbitSettingsGeneralPage {
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private statusText: string = '';
  @Local private statusIsError: boolean = false;
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
  }

  private generalBinding(scopeKey: string): OrbitSettingsControlBinding {
    return createSettingsControlBinding(
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      this.visibleEpoch,
      scopeKey
    );
  }

  private isGeneralControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      binding.scopeKey
    );
  }

  @Computed
  get boundLanguages(): GeneralOptionBinding[] {
    const control = this.generalBinding('general_language');
    const out: GeneralOptionBinding[] = [];
    for (let i = 0; i < ORBIT_LANGUAGE_MODES.length; i++) {
      out.push({ value: ORBIT_LANGUAGE_MODES[i], control: control });
    }
    return out;
  }

  @Computed
  get boundSendModes(): GeneralOptionBinding[] {
    const control = this.generalBinding('general_send_behavior');
    const out: GeneralOptionBinding[] = [];
    for (let i = 0; i < ORBIT_ACTIVE_TURN_SEND_MODES.length; i++) {
      out.push({ value: ORBIT_ACTIVE_TURN_SEND_MODES[i], control: control });
    }
    return out;
  }

  @Computed
  get boundPermissionModes(): GeneralOptionBinding[] {
    const control = this.generalBinding('general_default_mode');
    const out: GeneralOptionBinding[] = [];
    for (let i = 0; i < DEFAULT_PERMISSION_MODES.length; i++) {
      out.push({ value: DEFAULT_PERMISSION_MODES[i], control: control });
    }
    return out;
  }

  @Computed
  get normalizedDefaultPermissionMode(): string {
    return normalizeModeSlug(this.store.defaultPermissionMode);
  }

  private languageLabel(code: string): Resource {
    if (code === 'en') {
      return $r('app.string.settings_lang_en');
    }
    if (code === 'zh_CN') {
      return $r('app.string.settings_lang_zh');
    }
    if (code === 'ja_JP') {
      return $r('app.string.settings_lang_ja');
    }
    return $r('app.string.settings_lang_system');
  }

  private sendBehaviorLabel(mode: string): Resource {
    if (mode === 'steer') {
      return $r('app.string.settings_send_steer');
    }
    return $r('app.string.settings_send_queue');
  }

  private sendBehaviorDesc(mode: string): Resource {
    if (mode === 'steer') {
      return $r('app.string.settings_send_steer_desc');
    }
    return $r('app.string.settings_send_queue_desc');
  }

  private permissionModeLabel(mode: string): Resource {
    if (mode === 'auto') {
      return $r('app.string.settings_mode_auto');
    }
    if (mode === 'accept_edits') {
      return $r('app.string.settings_mode_accept_edits');
    }
    if (mode === 'full_access') {
      return $r('app.string.settings_mode_full_access');
    }
    return $r('app.string.settings_mode_default');
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_general_language_section'), isFirst: true })
          }

          ListItemGroup() {
            ForEach(
              this.boundLanguages,
              (row: GeneralOptionBinding): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Text(this.languageLabel(row.value))
                      .attributeModifier(
                        orbitTextSubhead(
                          this.store.appLanguage === row.value
                            ? ORBIT_COLOR.accentPrimary
                            : ORBIT_COLOR.fgPrimary,
                          this.store.appLanguage === row.value ? FontWeight.Medium : FontWeight.Regular
                        )
                      )
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .layoutWeight(1)
                      .textAlign(TextAlign.Start)

                    if (this.store.appLanguage === row.value) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(15)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                        .flexShrink(0)
                    }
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
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilitySelected(this.store.appLanguage === row.value)
                  .onClick((): void => {
                    if (!this.isGeneralControlActive(row.control)) {
                      return;
                    }
                    this.store.setAppLanguage(row.value);
                    this.statusText = '';
                    this.statusIsError = false;
                  })
                }
              },
              (row: GeneralOptionBinding): string => `lang_${row.control.renderKey}_${row.value}`
            )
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

          ListItem() {
            Text($r('app.string.settings_general_language_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding({ left: OrbitTokens.SPACE_XS, top: OrbitTokens.SPACE_XS })
          }

          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_general_send_section') })
          }

          ListItemGroup() {
            ForEach(
              this.boundSendModes,
              (row: GeneralOptionBinding): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Column({ space: 2 }) {
                      Text(this.sendBehaviorLabel(row.value))
                        .attributeModifier(
                          orbitTextSubhead(
                            this.store.activeTurnSendBehavior === row.value
                              ? ORBIT_COLOR.accentPrimary
                              : ORBIT_COLOR.fgPrimary,
                            FontWeight.Medium
                          )
                        )
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      Text(this.sendBehaviorDesc(row.value))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    if (this.store.activeTurnSendBehavior === row.value) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(15)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                        .flexShrink(0)
                    }
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .alignItems(VerticalAlign.Center)
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilitySelected(this.store.activeTurnSendBehavior === row.value)
                  .onClick((): void => {
                    if (!this.isGeneralControlActive(row.control)) {
                      return;
                    }
                    this.store.setActiveTurnSendBehavior(row.value);
                  })
                }
              },
              (row: GeneralOptionBinding): string => `send_${row.control.renderKey}_${row.value}`
            )
            ListItem() {
              OrbitSettingsSwitchRow({
                label: $r('app.string.settings_general_enter_to_send'),
                description: $r('app.string.settings_general_enter_to_send_desc'),
                isOn: this.store.enterToSend,
                onToggle: (nextVal: boolean): void => {
                  this.store.setEnterToSend(nextVal);
                }
              })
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

          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_general_default_mode_section') })
          }

          ListItemGroup() {
            ForEach(
              this.boundPermissionModes,
              (row: GeneralOptionBinding): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Text(this.permissionModeLabel(row.value))
                      .attributeModifier(
                        orbitTextSubhead(
                          this.normalizedDefaultPermissionMode === row.value
                            ? ORBIT_COLOR.accentPrimary
                            : ORBIT_COLOR.fgPrimary,
                          this.normalizedDefaultPermissionMode === row.value
                            ? FontWeight.Medium
                            : FontWeight.Regular
                        )
                      )
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .layoutWeight(1)
                      .textAlign(TextAlign.Start)

                    if (this.normalizedDefaultPermissionMode === row.value) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(15)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                        .flexShrink(0)
                    }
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
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilitySelected(this.normalizedDefaultPermissionMode === row.value)
                  .onClick((): void => {
                    if (!this.isGeneralControlActive(row.control)) {
                      return;
                    }
                    const res = this.store.setAccountDefaultPermissionMode(row.value);
                    if (!this.isGeneralControlActive(row.control)) {
                      return;
                    }
                    if (res.ok) {
                      this.store.triggerHapticPreset('selection');
                      this.statusText = '';
                      this.statusIsError = false;
                    } else {
                      this.store.triggerHapticPreset('warning');
                      this.statusText = res.errorDetail;
                      this.statusIsError = true;
                    }
                  })
                }
              },
              (row: GeneralOptionBinding): string => `defmode_${row.control.renderKey}_${row.value}`
            )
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

          if (this.statusText.length > 0) {
            ListItem() {
              Text(this.statusText)
                .attributeModifier(
                  orbitTextMeta(
                    this.statusIsError ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgSecondary
                  )
                )
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .padding({ left: OrbitTokens.SPACE_XS, top: OrbitTokens.SPACE_SM })
            }
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_general'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
    })
  }
}

@ComponentV2
export struct OrbitSettingsAppearancePage {
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;
  @Local private appearanceItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_appearance_system') },
    { text: $r('app.string.settings_appearance_light') },
    { text: $r('app.string.settings_appearance_dark') }
  ]);

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
  }

  @Computed
  get appearanceThemeBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.store.selectedHostId.trim(),
        this.store.hostSelectionEpoch,
        0,
        this.visibleEpoch,
        'appearance_theme'
      )
    ];
  }

  private isAppearanceControlActive(binding: OrbitSettingsControlBinding): boolean {
    return isSettingsControlBindingActive(
      binding,
      this.pageMounted,
      this.pageVisible,
      this.visibleEpoch,
      this.store.selectedHostId.trim(),
      this.store.hostSelectionEpoch,
      0,
      binding.scopeKey
    );
  }

  private selectAppearanceMode(binding: OrbitSettingsControlBinding, idx: number): void {
    if (!this.isAppearanceControlActive(binding)) {
      return;
    }
    if (idx >= 0 && idx < ORBIT_APPEARANCE_MODES.length) {
      this.store.setThemeMode(ORBIT_APPEARANCE_MODES[idx]);
    }
  }

  @Computed
  get appearanceIndex(): number {
    return resolveOrbitAppearanceIndex(this.store.themeMode);
  }

  @Computed
  get boundStepDisplayModes(): GeneralOptionBinding[] {
    const hostId = this.store.selectedHostId.trim();
    const out: GeneralOptionBinding[] = [];
    for (let i = 0; i < STEP_DISPLAY_MODES.length; i += 1) {
      const val = STEP_DISPLAY_MODES[i];
      out.push({
        value: val,
        control: createSettingsControlBinding(
          hostId,
          this.store.hostSelectionEpoch,
          0,
          this.visibleEpoch,
          `step_display_${val}`
        )
      });
    }
    return out;
  }

  private stepDisplayLabel(mode: string): Resource {
    if (mode === 'always_collapsed') {
      return $r('app.string.settings_stepDisplayCollapsed');
    }
    if (mode === 'always_expanded') {
      return $r('app.string.settings_stepDisplayExpanded');
    }
    return $r('app.string.settings_stepDisplayActive');
  }

  private stepDisplayDesc(mode: string): Resource {
    if (mode === 'always_collapsed') {
      return $r('app.string.settings_stepDisplayCollapsedDesc');
    }
    if (mode === 'always_expanded') {
      return $r('app.string.settings_stepDisplayExpandedDesc');
    }
    return $r('app.string.settings_stepDisplayActiveDesc');
  }

  private selectStepDisplayMode(binding: OrbitSettingsControlBinding, mode: string): void {
    if (!this.isAppearanceControlActive(binding)) {
      return;
    }
    if (this.store.stepDisplayMode !== mode) {
      this.store.setStepDisplayMode(mode);
    }
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_appearance_theme_section'), isFirst: true })
          }

          ListItem() {
            Column({ space: OrbitTokens.SPACE_MD }) {
              ForEach(
                this.appearanceThemeBindings,
                (ctrl: OrbitSettingsControlBinding): void => {
                  CapsuleSegmentButtonV2({
                    items: this.appearanceItems,
                    selectedIndex: this.appearanceIndex,
                    onItemClicked: (idx: number): void => {
                      this.selectAppearanceMode(ctrl, idx);
                    },
                    itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                    itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                    itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                    itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT)
                  })
                    .width('100%')
                },
                (ctrl: OrbitSettingsControlBinding): string => `app_theme_${ctrl.renderKey}`
              )

              Text($r('app.string.settings_appearance_theme_hint'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .width('100%')
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .alignItems(HorizontalAlign.Start)
          }

          ListItem() {
            OrbitSectionHeader({ title: $r('app.string.settings_stepDisplay') })
          }

          ListItemGroup() {
            ForEach(
              this.boundStepDisplayModes,
              (row: GeneralOptionBinding): void => {
                ListItem() {
                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Column({ space: 2 }) {
                      Text(this.stepDisplayLabel(row.value))
                        .attributeModifier(
                          orbitTextSubhead(
                            this.store.stepDisplayMode === row.value
                              ? ORBIT_COLOR.accentPrimary
                              : ORBIT_COLOR.fgPrimary,
                            FontWeight.Medium
                          )
                        )
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      Text(this.stepDisplayDesc(row.value))
                        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    if (this.store.stepDisplayMode === row.value) {
                      SymbolGlyph($r('sys.symbol.checkmark'))
                        .fontSize(15)
                        .minFontScale(1)
                        .maxFontScale(1)
                        .fontColor([ORBIT_COLOR.accentPrimary])
                        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                        .accessibilityLevel('no')
                        .flexShrink(0)
                    }
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .alignItems(VerticalAlign.Center)
                  .focusable(true)
                  .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
                  .hoverEffect(HoverEffect.Highlight)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilitySelected(this.store.stepDisplayMode === row.value)
                  .onClick((): void => {
                    this.selectStepDisplayMode(row.control, row.value);
                  })
                }
              },
              (row: GeneralOptionBinding): string => `step_display_${row.control.renderKey}_${row.value}`
            )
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

          ListItem() {
            Text($r('app.string.settings_stepDisplayDesc'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding({ left: OrbitTokens.SPACE_XS, top: OrbitTokens.SPACE_XS })
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_appearance'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
      }
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
    })
  }
}

@ComponentV2
export struct OrbitSettingsNotificationsPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private visibleEpoch: number = 1;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  @Computed
  get pushPrefBindings(): OrbitSettingsControlBinding[] {
    return [
      createSettingsControlBinding(
        this.resolvedHostId(),
        this.store.hostSelectionEpoch,
        this.rootEpoch,
        this.visibleEpoch,
        'notifications_prefs'
      )
    ];
  }

  private isActionBindingActive(binding: OrbitSettingsControlBinding): boolean {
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

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.visibleEpoch += 1;
    this.store.probeNotificationPermission();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
  }

  private updatePushPrefField(binding: OrbitSettingsControlBinding, field: string, nextVal: boolean): void {
    if (!this.isActionBindingActive(binding)) {
      return;
    }
    const cur = this.store.pushPrefs;
    const updated: PushPreferencesDto = {
      enabled: field === 'enabled' ? nextVal : cur.enabled,
      notify_permission_required: field === 'permissions' ? nextVal : cur.notify_permission_required,
      notify_turn_completed: field === 'turns' ? nextVal : cur.notify_turn_completed,
      notify_agent_error: field === 'errors' ? nextVal : cur.notify_agent_error,
      notify_goal_finished: field === 'goals' ? nextVal : cur.notify_goal_finished,
      notify_timer_fired: field === 'timers' ? nextVal : cur.notify_timer_fired,
      include_message_preview: field === 'preview' ? nextVal : cur.include_message_preview
    };
    // `store.updatePushPreferences` triggers a selection haptic when syncing to a selected host;
    // only emit here in local-only mode so toggles never double-buzz.
    if (this.store.selectedHostId.trim().length === 0) {
      this.store.triggerHapticPreset('selection');
    }
    this.store.updatePushPreferences(updated);
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        List({ space: 0 }) {
          ListItem() {
            OrbitSectionHeader({
              title: $r('app.string.settings_item_notifications'),
              isFirst: true
            })
          }

          ForEach(
            this.pushPrefBindings,
            (binding: OrbitSettingsControlBinding): void => {
              ListItemGroup() {
                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.settings_push_master_switch'),
                    isOn: this.store.pushPrefs.enabled,
                    isInteractive: true,
                    isMaster: true,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.enabled) {
                        this.updatePushPrefField(binding, 'enabled', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.push_pref_permissions'),
                    isOn: this.store.pushPrefs.notify_permission_required,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.notify_permission_required) {
                        this.updatePushPrefField(binding, 'permissions', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.push_pref_turns'),
                    isOn: this.store.pushPrefs.notify_turn_completed,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.notify_turn_completed) {
                        this.updatePushPrefField(binding, 'turns', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.push_pref_errors'),
                    isOn: this.store.pushPrefs.notify_agent_error,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.notify_agent_error) {
                        this.updatePushPrefField(binding, 'errors', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.push_pref_goals'),
                    isOn: this.store.pushPrefs.notify_goal_finished,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.notify_goal_finished) {
                        this.updatePushPrefField(binding, 'goals', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.settings_push_pref_timers'),
                    isOn: this.store.pushPrefs.notify_timer_fired,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.notify_timer_fired) {
                        this.updatePushPrefField(binding, 'timers', val);
                      }
                    }
                  })
                }

                ListItem() {
                  OrbitSettingsSwitchRow({
                    label: $r('app.string.push_pref_preview'),
                    isOn: this.store.pushPrefs.include_message_preview,
                    isInteractive: this.store.pushPrefs.enabled,
                    onToggle: (val: boolean): void => {
                      if (!this.isActionBindingActive(binding)) {
                        return;
                      }
                      if (val !== this.store.pushPrefs.include_message_preview) {
                        this.updatePushPrefField(binding, 'preview', val);
                      }
                    }
                  })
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
            },
            (binding: OrbitSettingsControlBinding): string => `push_prefs_${binding.renderKey}`
          )
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .title($r('app.string.settings_item_notifications'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown((): void => {
      const wasHidden = !this.pageVisible;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.store.probeNotificationPermission();
      }
    })
    .onHidden((): void => {
      this.pageVisible = false;
      this.visibleEpoch += 1;
    })
  }
}
