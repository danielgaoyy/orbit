import {
  TurnFileDiffSummaryDto,
  basenameOfPath,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import { OrbitStageTurnModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron } from '../common/OrbitCommonControls';

@ComponentV2
export struct StageChangesBar {
  @Param turn: OrbitStageTurnModel = new OrbitStageTurnModel();
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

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
          SymbolGlyph($r('sys.symbol.doc_text'))
            .fontSize(13)
            .fontColor([this.store.palette.iconSecondary])

          if (this.turn.turnDiffs.length === 1) {
            Text(
              stripWorkspacePrefix(this.turn.turnDiffs[0].path, this.store.activeCwd) ||
                basenameOfPath(this.turn.turnDiffs[0].path)
            )
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          } else {
            Text($r('app.string.stage_files_changed', this.turn.turnDiffs.length))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }

          if (this.totalAdditions > 0) {
            Text(`+${this.totalAdditions}`)
              .attributeModifier(orbitTextMono(this.store.palette.statusDirect, FontWeight.Medium))
          }
          if (this.totalDeletions > 0) {
            Text(`-${this.totalDeletions}`)
              .attributeModifier(orbitTextMono(this.store.palette.statusDanger, FontWeight.Medium))
          }

          if (this.turn.turnDiffs.length === 1) {
            Text($r('app.string.stage_review_changes'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .flexShrink(0)
          }

          OrbitDisclosureChevron({
            expanded: this.turn.turnDiffs.length > 1 && this.turn.changesExpanded,
            iconSize: 12,
            slotSize: 16,
            iconColor: this.store.palette.fgMuted
          })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .backgroundColor(this.store.palette.subtleSurface)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          if (this.turn.turnDiffs.length === 1) {
            this.store.openGitInspector(this.turn.turnDiffs[0].path);
            this.store.triggerHapticPreset('selection');
            return;
          }
          const duration = this.store.reducedMotion ? 0 : 160;
          if (duration > 0) {
            this.getUIContext().animateTo({ duration: duration, curve: Curve.EaseInOut }, () => {
              this.turn.changesExpanded = !this.turn.changesExpanded;
            });
          } else {
            this.turn.changesExpanded = !this.turn.changesExpanded;
          }
          this.store.triggerHapticPreset('selection');
        })

        if (this.turn.turnDiffs.length > 1 && this.turn.changesExpanded) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              this.turn.turnDiffs,
              (diff: TurnFileDiffSummaryDto) => {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Text(stripWorkspacePrefix(diff.path, this.store.activeCwd) || basenameOfPath(diff.path))
                    .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)

                  if (diff.additions > 0) {
                    Text(`+${diff.additions}`)
                      .attributeModifier(orbitTextMono(this.store.palette.statusDirect, FontWeight.Medium))
                  }
                  if (diff.deletions > 0) {
                    Text(`-${diff.deletions}`)
                      .attributeModifier(orbitTextMono(this.store.palette.statusDanger, FontWeight.Medium))
                  }
                }
                .width('100%')
                .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .backgroundColor(this.store.palette.listCard)
                .borderRadius(OrbitTokens.RADIUS_SM)
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.store.openGitInspector(diff.path);
                })
              },
              (diff: TurnFileDiffSummaryDto): string => `diff_${diff.path}_${diff.additions}_${diff.deletions}`
            )
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding({ top: OrbitTokens.SPACE_XS })
    }
  }
}
