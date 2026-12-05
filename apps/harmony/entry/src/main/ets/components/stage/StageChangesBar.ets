import {
  TurnFileDiffSummaryDto,
  basenameOfPath
} from '../../model/OrbitTypes';
import { OrbitStageTurnModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { ORBIT_COLOR, OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';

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

  build() {
    if (this.turn.turnDiffs.length > 0) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_file_code_2'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.iconSecondary
          })

          if (this.turn.turnDiffs.length === 1) {
            Text(
              this.turn.turnDiffs[0].path.length > 0
                ? this.turn.turnDiffs[0].path
                : basenameOfPath(this.turn.turnDiffs[0].path)
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          } else {
            Text($r('app.string.stage_files_changed', this.turn.turnDiffs.length))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }

          if (this.totalAdditions > 0) {
            Text(`+${this.totalAdditions}`)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDirect, FontWeight.Medium))
          }
          if (this.totalDeletions > 0) {
            Text(`-${this.totalDeletions}`)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDanger, FontWeight.Medium))
          }

          if (this.turn.turnDiffs.length === 1) {
            Text($r('app.string.stage_review_changes'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .flexShrink(0)
          }

          OrbitDisclosureChevron({
            expanded: this.turn.turnDiffs.length > 1 && this.turn.changesExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(ORBIT_COLOR.subtleSurface)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          if (this.turn.turnDiffs.length === 1) {
            this.store.openTurnChangedFile(
              this.turn.turnDiffs[0].path,
              this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
              this.cwd.trim().length > 0 ? this.cwd : undefined
            );
            this.store.triggerHapticPreset('selection');
            return;
          }
          OrbitTheme.animateDisclosure(this.getUIContext(), this.store.reducedMotion, () => {
            this.turn.changesExpanded = !this.turn.changesExpanded;
          });
          this.store.triggerHapticPreset('selection');
        })

        if (this.turn.turnDiffs.length > 1 && this.turn.changesExpanded) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              this.turn.turnDiffs,
              (diff: TurnFileDiffSummaryDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text(diff.path.length > 0 ? diff.path : basenameOfPath(diff.path))
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)

                  if (diff.additions > 0) {
                    Text(`+${diff.additions}`)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDirect, FontWeight.Medium))
                  }
                  if (diff.deletions > 0) {
                    Text(`-${diff.deletions}`)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.statusDanger, FontWeight.Medium))
                  }
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .backgroundColor(ORBIT_COLOR.listCard)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.store.openTurnChangedFile(
                    diff.path,
                    this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
                    this.cwd.trim().length > 0 ? this.cwd : undefined
                  );
                  this.store.triggerHapticPreset('selection');
                })
              },
              (diff: TurnFileDiffSummaryDto): string => `diff_${diff.path}_${diff.additions}_${diff.deletions}`
            )
          }
          .width('100%')
          .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
        }
      }
      .width('100%')
      .padding({ top: OrbitTokens.SPACE_XS })
      .clip(true)
    }
  }
}
