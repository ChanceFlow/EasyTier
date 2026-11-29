package com.kkrainbow.easytier_flutter

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * Persists the user's desired VPN state across OS process restarts.
 *
 * Why: mature Android VPNs (WireGuard, Tailscale, ClashMeta, sing-box) survive
 * two different background pressures:
 *  1. `MainActivity` destroyed while `EasyTierVpnService` lives — handled by
 *     keeping the FlutterEngine + channels in [EasyTierApplication].
 *  2. The whole OS process killed under memory pressure and restarted via
 *     `START_STICKY` or Always-on VPN (`android.net.VpnService`). Without this
 *     store the restarted service receives a null intent and cannot know whether
 *     the user wanted the tunnel up (or which network profile owned it).
 *
 * All writes use synchronous `commit()` because Android may tear down or kill
 * the service immediately after the call returns.
 */
internal object VpnStateStore {
    private const val PREFS_NAME = "easytier_vpn_state"
    private const val KEY_WANT_RUNNING = "want_running"
    private const val KEY_SPEC_JSON = "spec_json"
    private const val KEY_PENDING_RESTORE = "pending_restore_instance_id"

    @Synchronized
    fun saveDesired(context: Context, spec: VpnTunnelSpec) {
        val json = JSONObject().apply {
            put("ipv4Cidr", spec.ipv4Cidr)
            put("ipv6Cidr", spec.ipv6Cidr ?: JSONObject.NULL)
            put("routes", JSONArray(spec.routes))
            put("dns", JSONArray(spec.dns))
            put("mtu", spec.mtu)
            put("session", spec.session)
            put("instanceId", spec.instanceId ?: JSONObject.NULL)
            put("disallowedApplications", JSONArray(spec.disallowedApplications))
        }.toString()
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_WANT_RUNNING, true)
            .putString(KEY_SPEC_JSON, json)
            .commit()
    }

    @Synchronized
    fun clearDesired(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_WANT_RUNNING, false)
            .remove(KEY_PENDING_RESTORE)
            .commit()
    }

    @Synchronized
    fun wantRunning(context: Context): Boolean =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_WANT_RUNNING, false)

    @Synchronized
    fun loadDesiredSpec(context: Context): VpnTunnelSpec? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_WANT_RUNNING, false)) return null
        val raw = prefs.getString(KEY_SPEC_JSON, null) ?: return null
        return try {
            val obj = JSONObject(raw)
            val ipv4 = obj.optString("ipv4Cidr", "").trim()
            if (ipv4.isEmpty()) return null
            VpnTunnelSpec(
                ipv4Cidr = ipv4,
                routes = obj.optJSONArray("routes").toStringList(),
                dns = obj.optJSONArray("dns").toStringList(),
                mtu = obj.optInt("mtu", EasyTierVpnService.DEFAULT_MTU)
                    .takeIf { it > 0 } ?: EasyTierVpnService.DEFAULT_MTU,
                ipv6Cidr = obj.optNullableString("ipv6Cidr")?.takeIf { it.contains('/') },
                session = obj.optString("session", EasyTierVpnService.DEFAULT_SESSION)
                    .ifBlank { EasyTierVpnService.DEFAULT_SESSION },
                instanceId = obj.optNullableString("instanceId"),
                disallowedApplications = obj.optJSONArray("disallowedApplications").toStringList(),
            )
        } catch (_: Throwable) {
            null
        }
    }

    @Synchronized
    fun savePendingRestore(context: Context, instanceId: String?) {
        val value = instanceId?.trim()?.takeIf { it.isNotEmpty() } ?: "__last__"
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_PENDING_RESTORE, value)
            .commit()
    }

    @Synchronized
    fun consumePendingRestore(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val value = prefs.getString(KEY_PENDING_RESTORE, null) ?: return null
        prefs.edit().remove(KEY_PENDING_RESTORE).commit()
        return value
    }

    private fun JSONObject.optNullableString(key: String): String? {
        if (!has(key) || isNull(key)) return null
        val value = optString(key, "").trim()
        return value.ifEmpty { null }
    }

    private fun JSONArray?.toStringList(): List<String> {
        if (this == null) return emptyList()
        val result = ArrayList<String>(length())
        for (i in 0 until length()) {
            val item = optString(i, "").trim()
            if (item.isNotEmpty()) result.add(item)
        }
        return result
    }
}
