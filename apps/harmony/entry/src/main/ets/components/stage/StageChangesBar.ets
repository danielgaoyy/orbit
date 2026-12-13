import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { TurnFileDiffSummaryDto } from '../../model/OrbitTypes';
import { OrbitStageTurnModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';

// Chrome-scale mono modifiers (1.45x maxFontScale) keep counters and paths aligned with
// sibling `orbitTextMeta` chrome labels instead of jumping to 2.0x body scale.
const CHANGES_HEADER_PATH_MONO_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgSecondary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const CHANGES_PATH_MONO_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgPrimary,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const CHANGES_ADD_MONO_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDirect,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const CHANGES_DEL_MONO_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDanger,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const CHANGES_HEADER_PRESS_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  ORBIT_COLOR.subtleSurface,
  ORBIT_COLOR.headerBtnPressed,
  true
);

const CHANGES_FILE_PRESS_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  ORBIT_COLOR.listCard,
  ORBIT_COLOR.headerBtnPressed,
  true
);

@ComponentV2
export struct StageChangesBar {
  @Param @Require turn: OrbitStageTurnModel;
  @Param hostId: string = '';
  @Param cwd: string = '';
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get totalAdditions(): number {
    let sum = 0;
    const diffs = this.turn.turnDiffs;
    for (let i = 0; i < diffs.length; i++) {
      sum += diffs[i].additions;
    }
    return sum;
  }

  @Computed
  get totalDeletions(): number {
    let sum = 0;
    const diffs = this.turn.turnDiffs;
    for (let i = 0; i < diffs.length; i++) {
      sum += diffs[i].deletions;
    }
    return sum;
  }

  private openDiffFile(path: string): void {
    this.store.openTurnChangedFile(
      path,
      this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
      this.cwd.trim().length > 0 ? this.cwd : undefined
    );
    this.store.triggerHapticPreset('selection');
  }

  private toggleExpanded(): void {
    // Apply disclosure state synchronously without `UIContext.animateTo`: animated ListItem
    // height changes inside `List.maintainVisibleContentPosition(true)` can jump the viewport.
    // The GPU-compositor chevron rotation inside `OrbitDisclosureChevron` remains animated.
    this.turn.changesExpanded = !this.turn.changesExpanded;
    this.store.triggerHapticPreset('selection');
  }

  @Builder
  private renderHeaderContent(): void {
    OrbitIcon({
      icon: OrbitGlyph.FILE_CODE,
      iconSize: 13,
      iconColor: ORBIT_COLOR.iconSecondary
    })
      .accessibilityLevel('no')

    if (this.turn.turnDiffs.length === 1) {
      Text(this.turn.turnDiffs[0].path)
        .attributeModifier(CHANGES_HEADER_PATH_MONO_MOD)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .ellipsisMode(EllipsisMode.CENTER)
        .layoutWeight(1)
    } else {
      Text($r('app.string.stage_files_changed', this.turn.turnDiffs.length))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }

    if (this.totalAdditions > 0) {
      Text(`+${this.totalAdditions}`)
        .attributeModifier(CHANGES_ADD_MONO_MOD)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }
    if (this.totalDeletions > 0) {
      Text(`-${this.totalDeletions}`)
        .attributeModifier(CHANGES_DEL_MONO_MOD)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }

    if (this.turn.turnDiffs.length === 1) {
      Text($r('app.string.stage_review_changes'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
        .maxLines(1)
        .flexShrink(0)
    }

    OrbitDisclosureChevron({
      expanded: this.turn.turnDiffs.length > 1 && this.turn.changesExpanded,
      iconSize: 12,
      slotSize: 16,
      iconColor: ORBIT_COLOR.fgMuted
    })
      .accessibilityLevel('no')
  }

  build() {
    if (this.turn.turnDiffs.length > 0) {
      Column() {
        Column({ space: 0 }) {
          if (this.turn.turnDiffs.length === 1) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderHeaderContent()
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .attributeModifier(CHANGES_HEADER_PRESS_MOD)
            .hoverEffect(HoverEffect.Highlight)
            .alignItems(VerticalAlign.Center)
            .accessibilityGroup(true)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText(this.turn.turnDiffs[0].path)
            .accessibilityDescription($r('app.string.stage_review_changes'))
            .onClick((): void => {
              guardClickAgainstDrawerSwipe((): void => {
                this.openDiffFile(this.turn.turnDiffs[0].path);
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          } else {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderHeaderContent()
            }
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .attributeModifier(CHANGES_HEADER_PRESS_MOD)
            .hoverEffect(HoverEffect.Highlight)
            .alignItems(VerticalAlign.Center)
            .accessibilityGroup(true)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText($r('app.string.stage_files_changed', this.turn.turnDiffs.length))
            .accessibilityStateDescription(
              this.turn.changesExpanded
                ? $r('app.string.a11y_state_expanded')
                : $r('app.string.a11y_state_collapsed')
            )
            .accessibilityDescription(
              this.turn.changesExpanded
                ? $r('app.string.action_collapse')
                : $r('app.string.action_expand')
            )
            .onClick((): void => {
              guardClickAgainstDrawerSwipe((): void => {
                this.toggleExpanded();
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          }

          if (this.turn.turnDiffs.length > 1 && this.turn.changesExpanded) {
            Repeat<TurnFileDiffSummaryDto>(this.turn.turnDiffs)
              .each((ri: RepeatItem<TurnFileDiffSummaryDto>): void => {
                Column({ space: 0 }) {
                  Divider()
                    .color(ORBIT_COLOR.hairline)
                    .strokeWidth(OrbitTokens.HAIRLINE)
                    .width('100%')

                  Row({ space: OrbitTokens.SPACE_SM }) {
                    Text(ri.item.path)
                      .attributeModifier(CHANGES_PATH_MONO_MOD)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .ellipsisMode(EllipsisMode.CENTER)
                      .layoutWeight(1)

                    if (ri.item.additions > 0) {
                      Text(`+${ri.item.additions}`)
                        .attributeModifier(CHANGES_ADD_MONO_MOD)
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                        .flexShrink(0)
                    }
                    if (ri.item.deletions > 0) {
                      Text(`-${ri.item.deletions}`)
                        .attributeModifier(CHANGES_DEL_MONO_MOD)
                        .fontFeature('"tnum" 1')
                        .maxLines(1)
                        .flexShrink(0)
                    }
                  }
                  .width('100%')
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_XS,
                    bottom: OrbitTokens.SPACE_XS
                  })
                  .attributeModifier(CHANGES_FILE_PRESS_MOD)
                  .hoverEffect(HoverEffect.Highlight)
                  .alignItems(VerticalAlign.Center)
                  .accessibilityGroup(true)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .accessibilityText(ri.item.path)
                  .accessibilityDescription($r('app.string.stage_review_changes'))
                  .onClick((): void => {
                    guardClickAgainstDrawerSwipe((): void => {
                      this.openDiffFile(ri.item.path);
                    });
                  }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                }
                .width('100%')
              })
              .key((diff: TurnFileDiffSummaryDto, index: number): string =>
                diff.path.length > 0 ? `diff_${diff.path}` : `diff_idx_${index}`
              )
          }
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')
      .padding({ top: OrbitTokens.SPACE_XS })
    }
  }
}
