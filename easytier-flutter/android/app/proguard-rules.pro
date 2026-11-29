# Keep JNI entry points and Java callbacks invoked via JNI reflection
# from libeasytier_android_jni.so (`onEvent(Ljava/lang/String;)V`).
-keep class com.easytier.jni.** { *; }
-keep interface com.easytier.jni.EasyTierEventCallback { *; }
-keepclassmembers class * implements com.easytier.jni.EasyTierEventCallback {
    public void onEvent(java.lang.String);
}
