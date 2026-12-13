import {
  CapsuleSegmentButtonV2,
  LengthMetrics,
  SegmentButtonV2Items
} from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  GuardianPolicyConfigDto,
  PermissionRuleRecordDto,
  UpsertPermissionRuleInputDto
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitSegmentSelectedBg,
  orbitSegmentSelectedFg,
  orbitSpanMetaFont,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitSectionHeader,
  OrbitSheetHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  OrbitPullRefreshController,
  OrbitSettingsControlBinding,
  OrbitSettingsRequestGuard,
  createSettingsControlBinding,
  isSettingsControlBindingActive,
  resolveSettingsDetailSafeLeftVp,
  settleSettingsPullRefreshWork
} from './OrbitSettingsNavModel';

const GUARDIAN_RISK_LEVELS: string[] = ['low', 'medium'];
const RULE_TOOL_KINDS: string[] = ['shell', 'file_write', 'file_read', 'mcp_tool', 'network', 'any'];
const RULE_DECISIONS: string[] = ['allow', 'deny'];

interface PermissionRuleRowBinding {
  rule: PermissionRuleRecordDto;
  control: OrbitSettingsControlBinding;
}

interface PermStringOptionBinding {
  value: string;
  control: OrbitSettingsControlBinding;
}

function defaultPatternKindForRuleTool(toolKind: string): string {
  if (toolKind === 'shell') {
    return 'command_prefix';
  }
  if (toolKind === 'file_write' || toolKind === 'file_read') {
    return 'path_glob';
  }
  return 'tool_name';
}

@ComponentV2
export struct OrbitSettingsPermissionsGuardianPage {
  @Param hostId: string = '';
  @Param rootEpoch: number = 0;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly guardianGuard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly rulesGuard: OrbitSettingsRequestGuard = new OrbitSettingsRequestGuard();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  @Local private guardian: GuardianPolicyConfigDto | null = null;
  @Local private loadingGuardian: boolean = false;
  @Local private savingGuardian: boolean = false;
  @Local private guardianError: string = '';
  @Local private rules: PermissionRuleRecordDto[] = [];
  @Local private loadingRules: boolean = false;
  @Local private rulesError: string = '';
  @Local private isRefreshing: boolean = false;
  @Local private showAddRule: boolean = false;
  @Local private ruleToolKind: string = 'shell';
  @Local private ruleDecision: string = 'allow';
  @Local private rulePattern: string = '';
  @Local private ruleFormError: string = '';
  @Local private savingRule: boolean = false;
  @Local private visibleEpoch: number = 1;
  @Local private guardianRiskItems: SegmentButtonV2Items = new SegmentButtonV2Items([
    { text: $r('app.string.settings_risk_low') },
    { text: $r('app.string.settings_risk_medium') }
  ]);
  private hasHiddenSinceAppear: boolean = false;
  private pageMounted: boolean = false;
  private pageVisible: boolean = false;

  private resolvedHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId.trim();
  }

  private currentPermActionBinding(scopeKey: string): OrbitSettingsControlBinding {
    return createSettingsControlBinding(
      this.resolvedHostId(),
      this.store.hostSelectionEpoch,
      this.rootEpoch,
      this.visibleEpoch,
      scopeKey
    );
  }

  private isPermActionActive(binding: OrbitSettingsControlBinding): boolean {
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

  @Computed
  get boundRuleRows(): PermissionRuleRowBinding[] {
    const control = this.currentPermActionBinding('rules');
    const out: PermissionRuleRowBinding[] = [];
    for (let i = 0; i < this.rules.length; i++) {
      out.push({ rule: this.rules[i], control: control });
    }
    return out;
  }

  @Computed
  get guardianControlBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('guardian')];
  }
  @Computed
  get rulesPatternBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_pattern')];
  }
  @Computed
  get rulesSaveBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_save')];
  }
  @Computed
  get rulesAddToggleBindings(): OrbitSettingsControlBinding[] {
    return [this.currentPermActionBinding('rules_toggle_add')];
  }

  @Computed get guardianEnabled(): boolean {
    return this.guardian !== null && this.guardian.enabled;
  }
  @Computed get guardianRiskIndex(): number {
    return this.guardian !== null && this.guardian.auto_approve_max_risk === 'medium' ? 1 : 0;
  }
  @Computed get guardianAllowReadOnly(): boolean {
    return this.guardian !== null && this.guardian.allow_read_only_tools;
  }
  @Computed get guardianAllowWorkspaceTests(): boolean {
    return this.guardian !== null && this.guardian.allow_workspace_tests;
  }
  @Computed get guardianTier2Enabled(): boolean {
    return this.guardian !== null && this.guardian.llm_tier2_enabled;
  }

  @Computed
  get boundRuleToolKinds(): PermStringOptionBinding[] {
    const control = this.currentPermActionBinding('perm_rule_kind');
    const out: PermStringOptionBinding[] = [];
    for (let i = 0; i < RULE_TOOL_KINDS.length; i++) {
      out.push({ value: RULE_TOOL_KINDS[i], control: control });
    }
    return out;
  }

  @Computed
  get boundRuleDecisions(): PermStringOptionBinding[] {
    const control = this.currentPermActionBinding('perm_rule_decision');
    const out: PermStringOptionBinding[] = [];
    for (let i = 0; i < RULE_DECISIONS.length; i++) {
      out.push({ value: RULE_DECISIONS[i], control: control });
    }
    return out;
  }

  private ruleToolKindLabel(kind: string): Resource {
    if (kind === 'shell') {
      return $r('app.string.settings_rule_tool_shell');
    }
    if (kind === 'file_write') {
      return $r('app.string.settings_rule_tool_file_write');
    }
    if (kind === 'file_read') {
      return $r('app.string.settings_rule_tool_file_read');
    }
    if (kind === 'mcp_tool') {
      return $r('app.string.settings_rule_tool_mcp');
    }
    if (kind === 'network') {
      return $r('app.string.settings_rule_tool_network');
    }
    return $r('app.string.settings_rule_tool_any');
  }

  private rulePatternPlaceholder(): Resource {
    const patKind = defaultPatternKindForRuleTool(this.ruleToolKind);
    if (patKind === 'path_glob') {
      return $r('app.string.settings_rule_pattern_placeholder_path');
    }
    if (patKind === 'tool_name') {
      return $r('app.string.settings_rule_pattern_placeholder_tool');
    }
    return $r('app.string.settings_rule_pattern_placeholder');
  }

  aboutToAppear(): void {
    this.pageMounted = true;
    this.pageVisible = true;
    this.hasHiddenSinceAppear = false;
    this.visibleEpoch += 1;
    this.guardianGuard.setVisible(true);
    this.rulesGuard.setVisible(true);
    void this.loadAllData();
  }

  aboutToDisappear(): void {
    this.pageMounted = false;
    this.pageVisible = false;
    this.visibleEpoch += 1;
    this.guardianGuard.unmount();
    this.rulesGuard.unmount();
    this.pullRefreshCtrl.unmount();
    this.isRefreshing = false;
    this.loadingGuardian = false;
    this.loadingRules = false;
    this.savingGuardian = false;
    this.savingRule = false;
    this.showAddRule = false;
  }

  @Monitor('hostId', 'rootEpoch', 'store.hostSelectionEpoch')
  onHostChanged(_mon: IMonitor): void {
    this.guardianGuard.invalidate(this.resolvedHostId(), 'guardian');
    this.rulesGuard.invalidate(this.resolvedHostId(), 'rules');
    this.pullRefreshCtrl.onScopeChanged(this.resolvedHostId());
    this.isRefreshing = false;
    this.guardian = null;
    this.savingGuardian = false;
    this.guardianError = '';
    this.rules = [];
    this.savingRule = false;
    this.showAddRule = false;
    this.rulesError = '';
    this.ruleFormError = '';
    if (this.pageMounted && this.pageVisible) {
      void this.loadAllData();
    }
  }

  private async loadAllData(): Promise<void> {
    await Promise.all<void>([this.loadGuardian(), this.loadRules()]);
  }

  private handlePullRefresh(): void {
    const scope = `${this.resolvedHostId()}::permissions_guardian::${this.visibleEpoch}`;
    this.store.triggerHapticPreset('selection');
    void this.pullRefreshCtrl.run(
      scope,
      async (): Promise<void> => {
        await settleSettingsPullRefreshWork(async (): Promise<void> => {
          await this.loadAllData();
        });
      },
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  private async loadGuardian(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loadingGuardian = false;
      return;
    }
    const target = this.resolvedHostId();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.guardianGuard.beginLoad(target, 'guardian', this.store.hostSelectionEpoch, this.rootEpoch);
    if (target.length === 0) {
      this.loadingGuardian = false;
      return;
    }
    this.loadingGuardian = true;
    this.guardianError = '';
    try {
      const res = await this.store.getGuardianConfigScoped(target);
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        capturedVisibleEpoch !== this.visibleEpoch ||
        !this.guardianGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.loadingGuardian = false;
      if (res.ok && res.data !== null) {
        this.guardian = res.data;
      } else {
        this.guardianError = res.errorDetail;
      }
    } catch (_err) {
      if (
        this.pageMounted &&
        this.pageVisible &&
        capturedVisibleEpoch === this.visibleEpoch &&
        this.guardianGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.loadingGuardian = false;
      }
    }
  }

  private saveGuardian(next: GuardianPolicyConfigDto, binding: OrbitSettingsControlBinding): void {
    if (!this.isPermActionActive(binding) || binding.hostId.length === 0 || this.savingGuardian) {
      return;
    }
    const token = this.guardianGuard.beginItemWrite(
      binding.hostId,
      'guardian',
      'policy',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.savingGuardian = true;
    this.guardianError = '';
    this.store.updateGuardianConfigScoped(binding.hostId, next).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.guardianGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.savingGuardian = false;
      if (res.ok && res.data !== null) {
        const nextPolicy = res.data;
        const toggleDisclosure = this.guardian === null || this.guardian.enabled !== nextPolicy.enabled;
        if (toggleDisclosure) {
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.reducedMotion,
            (): void => {
              this.guardian = nextPolicy;
            }
          );
        } else {
          this.guardian = nextPolicy;
        }
        this.store.triggerHapticPreset('success');
      } else {
        this.guardianError = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.guardianGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.savingGuardian = false;
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private cloneGuardianWith(
    field: string,
    boolVal: boolean,
    riskVal: string = ''
  ): GuardianPolicyConfigDto | null {
    const cur = this.guardian;
    if (cur === null) {
      return null;
    }
    return {
      enabled: field === 'enabled' ? boolVal : cur.enabled,
      auto_approve_max_risk: field === 'risk' && riskVal.length > 0 ? riskVal : cur.auto_approve_max_risk,
      use_ai_classifier_for_medium: field === 'ai_medium' ? boolVal : cur.use_ai_classifier_for_medium,
      classifier_timeout_ms: cur.classifier_timeout_ms,
      allow_read_only_tools: field === 'read_only' ? boolVal : cur.allow_read_only_tools,
      allow_workspace_tests: field === 'tests' ? boolVal : cur.allow_workspace_tests,
      blocked_command_patterns: cur.blocked_command_patterns,
      trusted_command_prefixes: cur.trusted_command_prefixes,
      llm_tier2_enabled: field === 'tier2' ? boolVal : cur.llm_tier2_enabled,
      llm_provider: cur.llm_provider,
      llm_model: cur.llm_model,
      llm_timeout_ms: cur.llm_timeout_ms
    };
  }

  private async loadRules(): Promise<void> {
    if (!this.pageMounted || !this.pageVisible) {
      this.loadingRules = false;
      return;
    }
    const target = this.resolvedHostId();
    const capturedVisibleEpoch = this.visibleEpoch;
    const token = this.rulesGuard.beginLoad(target, 'rules', this.store.hostSelectionEpoch, this.rootEpoch);
    if (target.length === 0) {
      this.loadingRules = false;
      return;
    }
    this.loadingRules = true;
    this.rulesError = '';
    try {
      const res = await this.store.listPermissionRulesScoped(target, null);
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        capturedVisibleEpoch !== this.visibleEpoch ||
        !this.rulesGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.loadingRules = false;
      if (res.ok && res.data !== null) {
        this.rules = res.data;
      } else {
        this.rulesError = res.errorDetail;
      }
    } catch (_err) {
      if (
        this.pageMounted &&
        this.pageVisible &&
        capturedVisibleEpoch === this.visibleEpoch &&
        this.rulesGuard.isCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.loadingRules = false;
      }
    }
  }

  private saveNewRule(binding: OrbitSettingsControlBinding): void {
    if (!this.isPermActionActive(binding)) {
      return;
    }
    const target = binding.hostId;
    const pat = this.rulePattern.trim();
    if (target.length === 0 || pat.length === 0 || this.savingRule) {
      return;
    }
    const input: UpsertPermissionRuleInputDto = {
      scope_kind: 'host',
      tool_kind: this.ruleToolKind,
      pattern_kind: defaultPatternKindForRuleTool(this.ruleToolKind),
      pattern: pat,
      decision: this.ruleDecision,
      source: 'manual'
    };
    const token = this.rulesGuard.beginItemWrite(
      target,
      'rules',
      'create',
      binding.hostSelectionEpoch,
      binding.rootEpoch
    );
    this.savingRule = true;
    this.ruleFormError = '';
    this.store.upsertPermissionRuleScoped(target, input).then((res) => {
      if (
        !this.pageMounted ||
        !this.pageVisible ||
        binding.visibleEpoch !== this.visibleEpoch ||
        !this.rulesGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        return;
      }
      this.savingRule = false;
      if (res.ok && res.data !== null) {
        this.rulePattern = '';
        this.ruleFormError = '';
        this.showAddRule = false;
        this.store.showToastResource($r('app.string.settings_rule_saved_toast'), false);
        this.store.triggerHapticPreset('success');
        void this.loadRules();
      } else {
        this.ruleFormError = res.errorDetail;
        this.store.triggerHapticPreset('warning');
      }
    }).catch((_err: Object): void => {
      if (
        this.pageMounted &&
        this.rulesGuard.isItemWriteCurrent(token, this.store.hostSelectionEpoch, this.rootEpoch)
      ) {
        this.savingRule = false;
        this.store.triggerHapticPreset('warning');
      }
    });
  }

  private confirmDeleteRule(row: PermissionRuleRowBinding): void {
    if (!this.isPermActionActive(row.control) || row.control.hostId.length === 0) {
      return;
    }
    const rule = row.rule;
    const snap = this.rulesGuard.freezeDeleteConfirm(
      row.control.hostId,
      'rules',
      '',
      rule.id,
      row.control.hostSelectionEpoch,
      row.control.rootEpoch
    );
    this.getUIContext().showAlertDialog({
      title: $r('app.string.settings_rule_delete_title'),
      message: $r('app.string.settings_rule_delete_message', rule.pattern),
      autoCancel: true,
      cancel: () => {
        this.rulesGuard.cancelDeleteConfirm();
      },
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {
          this.rulesGuard.cancelDeleteConfirm();
        }
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          if (
            !this.isPermActionActive(row.control) ||
            !this.rulesGuard.isDeleteConfirmValid(
              snap,
              this.resolvedHostId(),
              'rules',
              '',
              this.store.hostSelectionEpoch,
              this.rootEpoch
            )
          ) {
            return;
          }
          const writeToken = this.rulesGuard.beginItemWrite(
            snap.hostId,
            'rules',
            snap.itemId,
            snap.globalHostEpoch,
            snap.rootEpoch
          );
          this.store.deletePermissionRuleScoped(snap.hostId, snap.itemId).then((res) => {
            if (
              !this.pageMounted ||
              !this.pageVisible ||
              row.control.visibleEpoch !== this.visibleEpoch ||
              !this.rulesGuard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)
            ) {
              return;
            }
            if (res.ok) {
              this.store.showToastResource($r('app.string.settings_rule_deleted_toast'), false);
              this.store.triggerHapticPreset('warning');
              this.rules = this.rules.filter((r: PermissionRuleRecordDto): boolean => r.id !== snap.itemId);
            } else {
              this.rulesError = res.errorDetail;
              this.store.triggerHapticPreset('warning');
            }
          }).catch((_err: Object): void => {
            if (
              this.pageMounted &&
              this.pageVisible &&
              this.rulesGuard.isItemWriteCurrent(writeToken, this.store.hostSelectionEpoch, this.rootEpoch)
            ) {
              this.store.triggerHapticPreset('warning');
            }
          });
        }
      }
    });
  }

  @Builder
  private renderCreateRuleButton() {
    ForEach(
      this.rulesAddToggleBindings,
      (ctrl: OrbitSettingsControlBinding): void => {
        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .accessibilityText($r('app.string.settings_rule_add_title'))
          .onClick((): void => {
            if (!this.isPermActionActive(ctrl)) {
              return;
            }
            this.ruleFormError = '';
            this.showAddRule = true;
            this.store.triggerHapticPreset('selection');
          })
      },
      (ctrl: OrbitSettingsControlBinding): string => `rules_add_t_${ctrl.renderKey}`
    )
  }

  @Builder
  private renderAddRuleSheet() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: $r('app.string.settings_rule_add_title'),
        onClose: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.showAddRule = false;
        }
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.ruleFormError.length > 0) {
            Text(this.ruleFormError)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_MD)
          }

          // 1. Decision (Allow / Deny)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_decision_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Row({ space: OrbitTokens.SPACE_XS }) {
              ForEach(
                this.boundRuleDecisions,
                (row: PermStringOptionBinding): void => {
                  Button(
                    row.value === 'allow'
                      ? $r('app.string.settings_rule_decision_allow')
                      : $r('app.string.settings_rule_decision_deny'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(
                        this.ruleDecision === row.value
                          ? ORBIT_COLOR.onAccent
                          : ORBIT_COLOR.fgSecondary,
                        this.ruleDecision === row.value
                          ? ORBIT_COLOR.accentPrimaryFill
                          : ORBIT_COLOR.listCard
                      )
                    )
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                    .layoutWeight(1)
                    .accessibilitySelected(this.ruleDecision === row.value)
                    .accessibilityDescription($r('app.string.settings_rule_decision_label'))
                    .onClick((): void => {
                      if (!this.isPermActionActive(row.control)) {
                        return;
                      }
                      this.ruleDecision = row.value;
                      this.store.triggerHapticPreset('selection');
                    })
                },
                (row: PermStringOptionBinding): string => `rdec_${row.control.renderKey}_${row.value}`
              )
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 2. Tool Kind (localized)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_tool_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            Scroll() {
              Row({ space: OrbitTokens.SPACE_XS }) {
                ForEach(
                  this.boundRuleToolKinds,
                  (row: PermStringOptionBinding): void => {
                    Button(this.ruleToolKindLabel(row.value), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(
                          this.ruleToolKind === row.value
                            ? ORBIT_COLOR.onAccent
                            : ORBIT_COLOR.fgSecondary,
                          this.ruleToolKind === row.value
                            ? ORBIT_COLOR.accentPrimaryFill
                            : ORBIT_COLOR.listCard
                        )
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                      .accessibilitySelected(this.ruleToolKind === row.value)
                      .accessibilityDescription($r('app.string.settings_rule_tool_label'))
                      .onClick((): void => {
                        if (!this.isPermActionActive(row.control)) {
                          return;
                        }
                        this.ruleToolKind = row.value;
                        this.store.triggerHapticPreset('selection');
                      })
                  },
                  (row: PermStringOptionBinding): string => `rtk_${row.control.renderKey}_${row.value}`
                )
              }
            }
            .align(Alignment.Start)
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 3. Pattern input (stable key keeps IME focus when switching tool kind)
          Column({ space: OrbitTokens.SPACE_XS }) {
            Text($r('app.string.settings_rule_pattern_label'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)

            ForEach(
              this.rulesPatternBindings,
              (ctrl: OrbitSettingsControlBinding): void => {
                TextInput({
                  placeholder: this.rulePatternPlaceholder(),
                  text: this.rulePattern
                })
                  .attributeModifier(
                    orbitInputMono(
                      ORBIT_COLOR.fgPrimary,
                      ORBIT_COLOR.fgMuted,
                      ORBIT_COLOR.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                  .borderRadius(OrbitTokens.RADIUS_MD)
                  .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 0, bottom: 0 })
                  .width('100%')
                  .accessibilityText($r('app.string.settings_rule_pattern_input_a11y'))
                  .onChange((v: string): void => {
                    if (!this.isPermActionActive(ctrl)) {
                      return;
                    }
                    this.rulePattern = v;
                  })
              },
              (ctrl: OrbitSettingsControlBinding): string => `rules_pat_${ctrl.renderKey}`
            )
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          ForEach(
            this.rulesSaveBindings,
            (ctrl: OrbitSettingsControlBinding): void => {
              Button($r('app.string.action_save'), { type: ButtonType.Normal, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .enabled(!this.savingRule && this.rulePattern.trim().length > 0)
                .opacity(!this.savingRule && this.rulePattern.trim().length > 0 ? 1.0 : 0.45)
                .accessibilityText($r('app.string.action_save'))
                .onClick((): void => {
                  if (!this.isPermActionActive(ctrl)) {
                    return;
                  }
                  dismissHarmonyKeyboard(this.getUIContext());
                  this.saveNewRule(ctrl);
                })
            },
            (ctrl: OrbitSettingsControlBinding): string => `rules_save_${ctrl.renderKey}`
          )
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_MD,
          bottom: this.store.keyboardHeightVp > 0
            ? this.store.keyboardHeightVp + OrbitTokens.SPACE_LG
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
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
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
  }

  build() {
    NavDestination() {
      Column({ space: 0 }) {
        Refresh({ refreshing: $$this.isRefreshing }) {
          List({ space: OrbitTokens.SPACE_MD }) {
            // Guardian Policy (Default Permission Mode lives exclusively in General settings)
            ListItem() {
              OrbitSectionHeader({ title: $r('app.string.settings_guardian_section'), isFirst: true })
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
            } else {
              if (this.loadingGuardian && this.guardian === null) {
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
              }

              if (this.guardianError.length > 0) {
                ListItem() {
                  Text(this.guardianError)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                }
              }

              if (this.guardian !== null) {
                ForEach(
                  this.guardianControlBindings,
                  (ctrl: OrbitSettingsControlBinding): void => {
                    ListItemGroup() {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Text($r('app.string.settings_guardian_enable'))
                            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .layoutWeight(1)
                          Toggle({ type: ToggleType.Switch, isOn: this.guardianEnabled })
                            .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                            .switchPointColor(orbitSwitchPointColor(this.guardianEnabled))
                            .enabled(!this.savingGuardian)
                            .accessibilityText($r('app.string.settings_guardian_enable'))
                            .onChange((val: boolean): void => {
                              if (val !== this.guardianEnabled) {
                                const next = this.cloneGuardianWith('enabled', val);
                                if (next !== null) {
                                  this.saveGuardian(next, ctrl);
                                }
                              }
                            })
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
                      }

                      if (this.guardianEnabled) {
                        ListItem() {
                          Column({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_max_risk'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .width('100%')
                            CapsuleSegmentButtonV2({
                              items: this.guardianRiskItems,
                              selectedIndex: this.guardianRiskIndex,
                              onItemClicked: (idx: number): void => {
                                if (this.savingGuardian || idx < 0 || idx >= GUARDIAN_RISK_LEVELS.length) {
                                  return;
                                }
                                const lvl = GUARDIAN_RISK_LEVELS[idx];
                                if (this.guardian !== null && this.guardian.auto_approve_max_risk !== lvl) {
                                  const next = this.cloneGuardianWith('risk', false, lvl);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
                              },
                              itemFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                              itemSelectedFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
                              itemSelectedBackgroundColor: orbitSegmentSelectedBg(this.store.palette),
                              itemSelectedFontColor: orbitSegmentSelectedFg(this.store.palette),
                              itemMaxFontScale: OrbitTokens.MAX_FONT_SCALE_CHROME,
                              itemMinHeight: LengthMetrics.vp(OrbitTokens.HIT_COMPACT)
                            })
                              .width('100%')
                              .enabled(!this.savingGuardian)
                              .opacity(this.savingGuardian ? 0.5 : 1)
                          }
                          .width('100%')
                          .padding({
                            left: OrbitTokens.SPACE_LG,
                            right: OrbitTokens.SPACE_LG,
                            top: OrbitTokens.SPACE_MD,
                            bottom: OrbitTokens.SPACE_MD
                          })
                          .alignItems(HorizontalAlign.Start)
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_read_only'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianAllowReadOnly })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianAllowReadOnly))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_read_only'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianAllowReadOnly) {
                                  const next = this.cloneGuardianWith('read_only', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
                              })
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_workspace_tests'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianAllowWorkspaceTests })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianAllowWorkspaceTests))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_workspace_tests'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianAllowWorkspaceTests) {
                                  const next = this.cloneGuardianWith('tests', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
                              })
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))

                        ListItem() {
                          Row({ space: OrbitTokens.SPACE_SM }) {
                            Text($r('app.string.settings_guardian_tier2'))
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .layoutWeight(1)
                            Toggle({ type: ToggleType.Switch, isOn: this.guardianTier2Enabled })
                              .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                              .switchPointColor(orbitSwitchPointColor(this.guardianTier2Enabled))
                              .enabled(!this.savingGuardian)
                              .accessibilityText($r('app.string.settings_guardian_tier2'))
                              .onChange((val: boolean): void => {
                                if (val !== this.guardianTier2Enabled) {
                                  const next = this.cloneGuardianWith('tier2', val);
                                  if (next !== null) {
                                    this.saveGuardian(next, ctrl);
                                  }
                                }
                              })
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
                        }
                        .transition(OrbitTheme.disclosureTransition(this.store.reducedMotion))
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
                  (ctrl: OrbitSettingsControlBinding): string => `guard_${ctrl.renderKey}`
                )
              }

              // Saved Permission Rules (create via bindSheet modal)
              ListItem() {
                OrbitSectionHeader({
                  title: $r('app.string.settings_rules_section'),
                  trailing: (): void => {
                    this.renderCreateRuleButton();
                  }
                })
              }

              if (this.rulesError.length > 0) {
                ListItem() {
                  Text(this.rulesError)
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_MD)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_MD)
                }
              }

              if (this.rules.length === 0 && !this.loadingRules) {
                ListItem() {
                  Text($r('app.string.settings_rules_empty'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .width('100%')
                    .padding(OrbitTokens.SPACE_LG)
                    .backgroundColor(ORBIT_COLOR.listCard)
                    .borderRadius(OrbitTokens.RADIUS_LG)
                }
              } else if (this.boundRuleRows.length > 0) {
                ListItemGroup() {
                  ForEach(
                    this.boundRuleRows,
                    (row: PermissionRuleRowBinding): void => {
                      ListItem() {
                        Row({ space: OrbitTokens.SPACE_SM }) {
                          Column({ space: 2 }) {
                            Text(row.rule.pattern)
                              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                              .maxLines(2)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .width('100%')
                            Text() {
                              Span(
                                row.rule.decision === 'allow'
                                  ? $r('app.string.settings_rule_decision_allow')
                                  : $r('app.string.settings_rule_decision_deny')
                              )
                                .font(orbitSpanMetaFont(FontWeight.Medium))
                                .fontColor(
                                  row.rule.decision === 'deny'
                                    ? ORBIT_COLOR.statusDanger
                                    : ORBIT_COLOR.statusDirect
                                )
                              Span(' · ')
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(this.ruleToolKindLabel(row.rule.tool_kind))
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(' · ')
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                              Span(
                                row.rule.scope_kind === 'project'
                                  ? $r('app.string.settings_rule_scope_project')
                                  : $r('app.string.settings_rule_scope_host')
                              )
                                .font(orbitSpanMetaFont())
                                .fontColor(ORBIT_COLOR.fgMuted)
                            }
                            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                          }
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Button($r('app.string.action_delete'), { type: ButtonType.Capsule, stateEffect: true })
                            .attributeModifier(
                              orbitButtonMeta(ORBIT_COLOR.statusDanger, ORBIT_COLOR.subtleSurface)
                            )
                            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
                            .flexShrink(0)
                            .accessibilityText($r('app.string.action_delete'))
                            .accessibilityDescription(row.rule.pattern)
                            .onClick((): void => {
                              this.confirmDeleteRule(row);
                            })
                        }
                        .width('100%')
                        .padding(OrbitTokens.SPACE_LG)
                        .alignItems(VerticalAlign.Center)
                      }
                    },
                    (row: PermissionRuleRowBinding): string => `prule_${row.control.renderKey}_${row.rule.id}`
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
              }
            }
          }
          .width('100%')
          .height('100%')
          .padding({
            left: OrbitTokens.SPACE_LG + resolveSettingsDetailSafeLeftVp(this.store.shellStore.breakpoint, this.store.safeLeftVp),
            right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
            top: OrbitTokens.SPACE_XS,
            bottom: this.store.keyboardHeightVp > 0
              ? OrbitTokens.SPACE_MD
              : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
          })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .onWillScroll(
            (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (
                (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
                isUserInitiatedScrollSource(scrollSource) &&
                Math.abs(scrollOffset) > 1
              ) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            }
          )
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
      .bindSheet($$this.showAddRule, this.renderAddRuleSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: false,
        radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        backgroundColor: ORBIT_COLOR.groupedCanvas,
        onWillDismiss: (action: DismissSheetAction): void => {
          if (action.reason === DismissReason.PRESS_BACK && this.store.keyboardHeightVp > 0) {
            dismissHarmonyKeyboard(this.getUIContext());
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          action.dismiss();
        }
      })
    }
    .title($r('app.string.settings_item_permissions_guardian'))
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .onShown(() => {
      const wasHidden =
        this.hasHiddenSinceAppear || !this.pageVisible || !this.guardianGuard.isVisible || !this.rulesGuard.isVisible;
      this.hasHiddenSinceAppear = false;
      this.pageVisible = true;
      if (wasHidden) {
        this.visibleEpoch += 1;
        this.guardianGuard.setVisible(true);
        this.rulesGuard.setVisible(true);
        void this.loadAllData();
      }
    })
    .onHidden(() => {
      this.hasHiddenSinceAppear = true;
      this.pageVisible = false;
      this.visibleEpoch += 1;
      this.guardianGuard.setVisible(false);
      this.rulesGuard.setVisible(false);
      this.pullRefreshCtrl.onScopeChanged('hidden');
      this.isRefreshing = false;
      this.loadingGuardian = false;
      this.loadingRules = false;
      this.savingGuardian = false;
      this.savingRule = false;
      this.showAddRule = false;
    })
  }
}
