import { OrbitSidePanelTab } from '../../model/stores/OrbitSidePanelStore';
import { OrbitSubagentCrewPanel } from './OrbitSubagentCrewPanel';
import {
  OrbitScopedBoardTabView,
  OrbitScopedFileViewerTabView,
  OrbitScopedFilesTabView,
  OrbitScopedGitTabView,
  OrbitScopedSideQuestionTabView,
  OrbitScopedTerminalTabView
} from './OrbitScopedToolTabs';
import {
  OrbitScopedBriefingTabView,
  OrbitScopedPeerTabView,
  OrbitScopedSubagentTabView
} from './OrbitScopedAgentTabs';

/**
 * Controlled content router for all 9 workspace `OrbitSidePanelKind` tab types.
 * Passes both `scopeKey` and explicit `tab` downward so every child isolates transient state
 * cleanly across scope switches and same-kind tab switches, reading ONLY `tab.*`.
 */
@ComponentV2
export struct OrbitSidePanelTabContent {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';
  @Param compactSheetMode: boolean = false;
  @Event onFilesPreviewChange: (previewing: boolean) => void = (_previewing: boolean) => {};

  build() {
    Column() {
      if (this.tab.kind === 'review') {
        OrbitScopedGitTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else if (this.tab.kind === 'files') {
        OrbitScopedFilesTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode,
          onPreviewStateChange: (previewing: boolean) => {
            this.onFilesPreviewChange(previewing);
          }
        })
      } else if (this.tab.kind === 'file') {
        OrbitScopedFileViewerTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else if (this.tab.kind === 'terminal') {
        OrbitScopedTerminalTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else if (this.tab.kind === 'board') {
        OrbitScopedBoardTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else if (this.tab.kind === 'side_question') {
        OrbitScopedSideQuestionTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else if (this.tab.kind === 'subagent') {
        if (this.tab.tabId.startsWith('crew:')) {
          OrbitSubagentCrewPanel({
            tab: this.tab,
            scopeKey: this.scopeKey,
            compactSheetMode: this.compactSheetMode
          })
        } else {
          OrbitScopedSubagentTabView({
            tab: this.tab,
            scopeKey: this.scopeKey,
            compactSheetMode: this.compactSheetMode
          })
        }
      } else if (this.tab.kind === 'peer') {
        OrbitScopedPeerTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      } else {
        OrbitScopedBriefingTabView({
          tab: this.tab,
          scopeKey: this.scopeKey,
          compactSheetMode: this.compactSheetMode
        })
      }
    }
    .width('100%')
    .layoutWeight(1)
  }
}
