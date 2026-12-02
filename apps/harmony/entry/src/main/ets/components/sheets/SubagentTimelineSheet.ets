import { TimelineItemDto } from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitTextBody,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon, OrbitSheetHeader } from '../common/OrbitCommonControls';
import { RichMarkdownView } from '../stage/RichMarkdownView';

@ComponentV2
export struct SubagentTimelineSheet {
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private itemKey(item: TimelineItemDto, idx: number): string {
    return `${item.item_type}_${item.seq}_${item.call_id ?? item.item_id ?? idx}`;
  }

  private itemSummary(item: TimelineItemDto): string {
    if ((item.text ?? '').trim().length > 0) {
      return (item.text ?? '').trim();
    }
    if ((item.summary_title ?? '').trim().length > 0) {
      return (item.summary_title ?? '').trim();
    }
    if (item.detail !== undefined) {
      if ((item.detail.command ?? '').trim().length > 0) {
        return `$ ${(item.detail.command ?? '').trim()}`;
      }
      if ((item.detail.path ?? '').trim().length > 0) {
        return (item.detail.path ?? '').trim();
      }
      if ((item.detail.tool_name ?? '').trim().length > 0) {
        return (item.detail.tool_name ?? '').trim();
      }
    }
    return item.item_type;
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: this.store.inspectedSubagentTitle.length > 0
          ? this.store.inspectedSubagentTitle
          : 'Subagent',
        subtitle: this.store.inspectedSubagentId.length > 0
          ? `${this.store.inspectedSubagentItems.length} events · ${this.store.inspectedSubagentId}`
          : '',
        onClose: () => {
          this.store.showSubagentSheet = false;
        }
      })

      if (this.store.inspectedSubagentItems.length === 0) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Blank()
          OrbitIcon({
            icon: $r('app.media.ic_lucide_users'),
            iconSize: 26,
            iconColor: this.store.palette.fgMuted
          })
          Text('No subagent timeline events loaded yet.')
            .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          Blank()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: OrbitTokens.SPACE_SM }) {
          Repeat<TimelineItemDto>(this.store.inspectedSubagentItems)
            .each((ri: RepeatItem<TimelineItemDto>) => {
              ListItem() {
                Column({ space: OrbitTokens.SPACE_XS }) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Text(ri.item.item_type.replace(/_/g, ' '))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                    Blank()
                    Text(`#${ri.item.seq}`)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.fgMuted))
                  }
                  .width('100%')

                  if (ri.item.item_type === 'assistant_message') {
                    RichMarkdownView({
                      blocks: ri.item.blocks ?? [],
                      fallbackText: ri.item.text ?? ''
                    })
                  } else {
                    Text(this.itemSummary(ri.item))
                      .attributeModifier(
                        ri.item.item_type === 'tool_call'
                          ? orbitTextMono(ORBIT_COLOR.fgPrimary)
                          : orbitTextBody(ORBIT_COLOR.fgPrimary)
                      )
                      .width('100%')
                      .copyOption(CopyOptions.LocalDevice)
                  }
                }
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .backgroundColor(ORBIT_COLOR.listCard)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              }
            })
            .key((item: TimelineItemDto, idx: number): string => this.itemKey(item, idx))
            .virtualScroll({ totalCount: this.store.inspectedSubagentItems.length })
        }
        .cachedCount(6)
        .width('100%')
        .layoutWeight(1)
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_LG + this.store.safeBottomVp
        })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
