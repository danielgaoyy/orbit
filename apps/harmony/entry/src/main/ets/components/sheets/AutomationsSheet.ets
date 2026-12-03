import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitAutomationsPage } from '../automations/OrbitAutomationsPage';

/**
 * Compatibility wrapper around standalone full-screen `OrbitAutomationsPage` so any caller
 * shares the exact same Settings-style standalone page, i18n resources, and state logic.
 */
@ComponentV2
export struct AutomationsSheet {
  @Local private store: OrbitHarmonyStore = orbitRuntime();

  build() {
    OrbitAutomationsPage({
      initialHostId: this.store.selectedHostId,
      initialAgentId: this.store.selectedAgentId.trim().length > 0 ? this.store.selectedAgentId : null,
      initialCwd: this.store.activeCwd.trim().length > 0 ? this.store.activeCwd : null,
      onClose: () => {
        this.store.showAutomationsSheet = false;
      }
    })
  }
}
