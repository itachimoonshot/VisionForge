# VisionForge Android ProGuard / R8 Rules

# Keep Flutter wrapper classes
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-dontwarn com.google.android.play.core.**

# Keep TensorFlow Lite Java / JNI bindings (tflite_flutter)
-keep class org.tensorflow.lite.** { *; }
-keep class org.tensorflow.lite.gpu.** { *; }
-keep class org.tensorflow.lite.nnapi.** { *; }
-keep class org.tensorflow.lite.flex.** { *; }
-dontwarn org.tensorflow.lite.**

# Keep JNI native methods
-keepclasseswithmembernames class * {
    native <methods>;
}
