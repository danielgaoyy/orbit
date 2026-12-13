import { OrbitHarmonyStore } from '../model/OrbitHarmonyStore';
import { orbitRuntime } from '../model/OrbitRuntime';
import { AdaptiveWorkspace } from '../components/shell/AdaptiveWorkspace';
import { registerOrbitSymbolFont } from '../theme/OrbitSymbolFont';
import { ORBIT_COLOR } from '../theme/OrbitTokens';

@Entry
@ComponentV2
struct Index {
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    registerOrbitSymbolFont(this.getUIContext());
  }

  onBackPress(): boolean {
    return this.store.handlePageBackPress();
  }

  onPageHide(): void {
    this.store.onAppPageHide();
  }

  build() {
    Column() {
      AdaptiveWorkspace()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ORBIT_COLOR.canvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
