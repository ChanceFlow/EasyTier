package com.easytier.jni

/**
 * Callback interface expected by `easytier-android-jni` (`onEvent(Ljava/lang/String;)V`).
 */
interface EasyTierEventCallback {
    fun onEvent(eventJson: String)
}

/**
 * JNI facade matching `easytier-contrib/easytier-android-jni/src/lib.rs`.
 * Loaded ONLY inside the `:vpn` background service process.
 */
object EasyTierJNI {
    init {
        System.loadLibrary("easytier_android_jni")
    }

    @JvmStatic
    external fun setTunFd(instanceName: String, fd: Int): Int

    @JvmStatic
    external fun parseConfig(config: String): Int

    @JvmStatic
    external fun parseConfigToJson(config: String): String?

    @JvmStatic
    external fun runNetworkInstance(config: String): Int

    @JvmStatic
    external fun retainNetworkInstance(instanceNames: Array<String>?): Int

    @JvmStatic
    external fun deleteNetworkInstance(instanceName: String): Int

    @JvmStatic
    external fun collectNetworkInfos(maxLength: Int): String?

    @JvmStatic
    external fun listInstances(maxLength: Int): String?

    @JvmStatic
    external fun callJsonRpc(
        serviceName: String,
        methodName: String,
        domainName: String?,
        payloadJson: String,
    ): String?

    @JvmStatic
    external fun getLastError(): String?

    @JvmStatic
    external fun getVersion(): String?

    @JvmStatic
    external fun startConfigServerClient(
        configServerUrl: String,
        hostname: String?,
        machineId: String,
        secureMode: Boolean,
        callback: Any?,
    ): Int

    @JvmStatic
    external fun stopConfigServerClient(): Int

    @JvmStatic
    external fun isConfigServerClientConnected(): Boolean

    @JvmStatic
    external fun setInstanceEventCallback(callback: Any?): Int

    @JvmStatic
    external fun clearInstanceEventCallback(): Int
}
