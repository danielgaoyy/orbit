import { OrbitHarmonyStore } from '../model/OrbitHarmonyStore';
import { orbitRuntime } from '../model/OrbitRuntime';
import { AdaptiveWorkspace } from '../components/shell/AdaptiveWorkspace';

@Entry
@ComponentV2
struct Index {
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  onBackPress(): boolean {
    return this.store.handlePageBackPress();
  }

  onPageHide(): void {
    OrbitHarmonyStore.getInstance().onAppPageHide();
  }

  build() {
    Column() {
      AdaptiveWorkspace()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
