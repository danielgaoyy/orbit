package dalvik.annotation.optimization

/**
 * Kotlin compile-time stub matching Android ART's internal `dalvik.annotation.optimization.FastNative`
 * (`Ldalvik/annotation/optimization/FastNative;`, `minSdk 29+`).
 *
 * Written in Kotlin (`.kt`) rather than `.java` so `kotlinc` emits the exact `BINARY` (`CLASS`)
 * retention annotation directly into DEX without triggering JDK 17/21 `javac --system` `java.base`
 * split-package rejection against AGP's synthetic `android.jar` JMOD.
 */
@Retention(AnnotationRetention.BINARY)
@Target(AnnotationTarget.FUNCTION)
annotation class FastNative
