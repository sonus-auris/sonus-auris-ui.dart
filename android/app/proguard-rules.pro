# NOT CURRENTLY APPLIED. `isMinifyEnabled = false` in app/build.gradle.kts, so
# R8 never runs and nothing in this file takes effect. It is kept because these
# are the rules the release build will need on the day R8 is enabled; see the
# release buildType comment in app/build.gradle.kts for how to turn it on.
#
# TFLite (tflite_flutter): the runtime references the optional GPU delegate
# classes reflectively; keep them and silence the missing-class warning for
# the Options inner class that only exists in the gpu-api artifact.
-keep class org.tensorflow.lite.** { *; }
-dontwarn org.tensorflow.lite.gpu.GpuDelegateFactory$Options
