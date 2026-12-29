# Required by UniFFI Kotlin + JNA in R8 release builds
-keep class com.sun.jna.** { *; }
-keep interface com.sun.jna.** { *; }
-dontwarn java.awt.**
-keep class uniffi.** { *; }
-keep interface uniffi.** { *; }
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod

# Required by Orbit Native v3 @FastNative JNI Hot-Path Bridge (minSdk 29+)
-keep @interface dalvik.annotation.optimization.FastNative
-keep class dev.orbit.android.ffi.OrbitFastJniBridge { *; }
-keepclasseswithmembernames class * {
    @dalvik.annotation.optimization.FastNative <methods>;
}

# ZXing QR decoder
-dontwarn com.google.zxing.**
