import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitSidePanelTab } from '../../model/stores/OrbitSidePanelStore';
import { OrbitScopedAutomationsTabView } from '../panel/OrbitScopedAutomationsTab';

/**
 * Thin compatibility wrapper around `OrbitScopedAutomationsTabView` so every Automations
 * entry point shares the exact same minimalist UI, i18n resources, and state logic.
 */
@ComponentV2
export struct AutomationsSheet {
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  private resolveBoundTab(): OrbitSidePanelTab {
    return {
      tabId: 'automations:sheet',
      kind: 'automations',
      hostId: this.store.selectedHostId,
      agentId: this.store.selectedAgentId.trim().length > 0 ? this.store.selectedAgentId : null,
      cwd: this.store.activeCwd.trim().length > 0 ? this.store.activeCwd : null,
      path: null,
      parentHostId: null,
      title: 'Automations',
      closable: false
    };
  }

  build() {
    Column() {
      OrbitScopedAutomationsTabView({
        tab: this.resolveBoundTab(),
        scopeKey: this.store.sidePanelStore.activeScopeKey
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.groupedCanvas)
  }
}
