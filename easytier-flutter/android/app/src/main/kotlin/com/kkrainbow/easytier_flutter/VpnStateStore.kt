package com.kkrainbow.easytier_flutter

import android.content.Context

/**
 * Persists the user's desired VPN instance, boot preference, and VPN options
 * inside the `:vpn` process (`easytier_vpn_state` SharedPreferences is ONLY
 * touched by the `:vpn` process to avoid multi-process SharedPreferences drift).
 */
internal object VpnStateStore {
    private const val PREFS_NAME = "easytier_vpn_state"
    private const val KEY_WANT_RUNNING = "want_running"
    private const val KEY_AUTO_START_ON_BOOT = "auto_start_on_boot"
    private const val KEY_AUTO_TUNNEL_RULE = "auto_tunnel_rule"
    private const val KEY_INSTANCE_ID = "instance_id"
    private const val KEY_SESSION_NAME = "session_name"
    private const val KEY_IPV4_CIDR = "ipv4_cidr"
    private const val KEY_VPN_OPTIONS_JSON = "vpn_options_json"

    @Synchronized
    fun setAutoStartOnBoot(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_AUTO_START_ON_BOOT, enabled)
            .commit()
    }

    @Synchronized
    fun isAutoStartOnBoot(context: Context): Boolean =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_AUTO_START_ON_BOOT, false)

    @Synchronized
    fun setAutoTunnelRule(context: Context, rule: String) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_AUTO_TUNNEL_RULE, rule)
            .commit()
    }

    @Synchronized
    fun getAutoTunnelRule(context: Context): String =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_AUTO_TUNNEL_RULE, "off") ?: "off"

    @Synchronized
    fun saveVpnOptions(context: Context, options: VpnOptions) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_VPN_OPTIONS_JSON, options.toJson().toString())
            .commit()
    }

    @Synchronized
    fun loadVpnOptions(context: Context): VpnOptions {
        val raw = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_VPN_OPTIONS_JSON, null)
        return VpnOptions.fromJson(raw)
    }

    @Synchronized
    fun saveDesiredInstance(
        context: Context,
        instanceId: String,
        sessionName: String,
        ipv4Cidr: String,
    ) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_WANT_RUNNING, true)
            .putString(KEY_INSTANCE_ID, instanceId)
            .putString(KEY_SESSION_NAME, sessionName)
            .putString(KEY_IPV4_CIDR, ipv4Cidr)
            .commit()
    }

    @Synchronized
    fun clearDesired(context: Context) {
        // Keep KEY_INSTANCE_ID so auto-start on boot and QS tile know which
        // profile to start next time.
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_WANT_RUNNING, false)
            .commit()
    }

    @Synchronized
    fun loadDesiredInstanceId(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_WANT_RUNNING, false)) return null
        return prefs.getString(KEY_INSTANCE_ID, null)?.trim()?.ifEmpty { null }
    }

    @Synchronized
    fun loadAutoBootInstanceId(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val shouldStart = prefs.getBoolean(KEY_WANT_RUNNING, false) ||
            prefs.getBoolean(KEY_AUTO_START_ON_BOOT, false)
        if (!shouldStart) return null
        return prefs.getString(KEY_INSTANCE_ID, null)?.trim()?.ifEmpty { null }
    }

    @Synchronized
    fun loadLastInstanceId(context: Context): String? =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_INSTANCE_ID, null)?.trim()?.ifEmpty { null }
}
