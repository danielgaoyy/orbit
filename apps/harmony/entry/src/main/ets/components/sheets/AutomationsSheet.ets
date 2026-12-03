import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitAutomationsPage } from '../automations/OrbitAutomationsPage';

/**
 * Compatibility wrapper around standalone full-screen `OrbitAutomationsPage` so any caller
 * shares the exact same Settings-style standalone page, i18n resources, and state logic.
 */
@ComponentV2
export struct AutomationsSheet {
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  private readonly handleClose: () => void = (): void => {
    this.store.showAutomationsSheet = false;
  };

  @Computed
  get resolvedInitialAgentId(): string | null {
    return this.store.selectedAgentId.trim().length > 0 ? this.store.selectedAgentId : null;
  }

  @Computed
  get resolvedInitialCwd(): string | null {
    return this.store.activeCwd.trim().length > 0 ? this.store.activeCwd : null;
  }

  build() {
    OrbitAutomationsPage({
      initialHostId: this.store.selectedHostId,
      initialAgentId: this.resolvedInitialAgentId,
      initialCwd: this.resolvedInitialCwd,
      onClose: this.handleClose
    })
  }
}
