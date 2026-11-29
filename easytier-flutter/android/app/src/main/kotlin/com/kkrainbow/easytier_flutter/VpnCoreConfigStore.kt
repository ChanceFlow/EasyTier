package com.kkrainbow.easytier_flutter

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/**
 * Single source of truth for persisted network configs inside the `:vpn`
 * background process.
 *
 * Uses the exact `easytier_flutter.json` schema inside `filesDir/easytier/`
 * (plus an optional cached `toml` string per entry) so existing networks from
 * earlier single-process FFI builds load seamlessly.
 */
internal class VpnCoreConfigStore(private val context: Context) {

    companion object {
        private const val TAG = "VpnCoreConfigStore"
        private const val STORE_DIR = "easytier"
        private const val STORE_FILE = "easytier_flutter.json"
    }

    data class StoredEntry(
        val id: String,
        val config: JSONObject,
        val toml: String,
    )

    private val entries = LinkedHashMap<String, StoredEntry>()
    var storePath: String? = null
        private set
    var storageWarning: String? = null
        private set

    @Synchronized
    fun load(): List<StoredEntry> {
        entries.clear()
        val dir = File(context.filesDir, STORE_DIR)
        val file = File(dir, STORE_FILE)
        storePath = file.absolutePath
        try {
            dir.mkdirs()
            if (!file.exists()) {
                importLegacyTemp(file)
            }
            if (file.exists()) {
                val raw = file.readText(Charsets.UTF_8)
                val root = JSONObject(raw)
                val list = root.optJSONArray("configs") ?: JSONArray()
                for (i in 0 until list.length()) {
                    val item = list.optJSONObject(i) ?: continue
                    val id = item.optString("id", "").trim()
                    val cfg = item.optJSONObject("config") ?: continue
                    if (id.isEmpty()) continue
                    val toml = item.optString("toml", "").trim().ifEmpty {
                        buildFallbackToml(id, cfg)
                    }
                    entries[id] = StoredEntry(id = id, config = cfg, toml = toml)
                }
            }
            storageWarning = null
        } catch (t: Throwable) {
            storageWarning = "Could not load configurations at ${file.absolutePath}: ${t.message}"
            Log.w(TAG, storageWarning, t)
        }
        return entries.values.toList()
    }

    @Synchronized
    fun all(): List<StoredEntry> = entries.values.toList()

    @Synchronized
    fun get(id: String): StoredEntry? = entries[id]

    @Synchronized
    fun findByInstanceName(name: String): StoredEntry? =
        entries.values.firstOrNull { it.config.optString("instanceName") == name }

    @Synchronized
    fun upsert(instanceId: String?, config: JSONObject, toml: String?): StoredEntry {
        val instName = config.optString("instanceName", "").trim()
        val resolvedId = when {
            !instanceId.isNullOrBlank() -> instanceId.trim()
            instName.isNotEmpty() -> findByInstanceName(instName)?.id ?: UUID.randomUUID().toString()
            else -> UUID.randomUUID().toString()
        }
        val effectiveToml = toml?.trim()?.takeIf { it.isNotEmpty() }
            ?: buildFallbackToml(resolvedId, config)
        val entry = StoredEntry(id = resolvedId, config = config, toml = effectiveToml)
        entries[resolvedId] = entry
        persistLocked()
        return entry
    }

    @Synchronized
    fun delete(id: String): StoredEntry? {
        val removed = entries.remove(id)
        if (removed != null) {
            persistLocked()
        }
        return removed
    }

    private fun persistLocked() {
        val dir = File(context.filesDir, STORE_DIR)
        val target = File(dir, STORE_FILE)
        storePath = target.absolutePath
        try {
            dir.mkdirs()
            val arr = JSONArray()
            for (entry in entries.values) {
                arr.put(
                    JSONObject().apply {
                        put("id", entry.id)
                        put("config", entry.config)
                        put("toml", entry.toml)
                    },
                )
            }
            val payload = JSONObject().apply {
                put("version", 1)
                put("configs", arr)
            }.toString()
            val tmp = File("${target.path}.tmp")
            tmp.writeText(payload, Charsets.UTF_8)
            if (!tmp.renameTo(target)) {
                target.writeText(payload, Charsets.UTF_8)
                tmp.delete()
            }
            storageWarning = null
        } catch (t: Throwable) {
            storageWarning = "Could not save configurations to ${target.absolutePath}: ${t.message}"
            Log.e(TAG, storageWarning, t)
        }
    }

    private fun importLegacyTemp(newFile: File) {
        val tmpDir = File(System.getProperty("java.io.tmpdir") ?: "/data/local/tmp")
        val legacyCandidates = listOf(
            File(File(tmpDir, "easytier_flutter"), STORE_FILE),
            File(File(tmpDir, ".easytier_flutter"), STORE_FILE),
        )
        for (legacy in legacyCandidates) {
            if (!legacy.exists()) continue
            try {
                newFile.writeText(legacy.readText(Charsets.UTF_8), Charsets.UTF_8)
                Log.i(TAG, "Migrated legacy config store from ${legacy.absolutePath}")
                return
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * Fallback canonical TOML serializer used only when an entry lacks a stored
     * `toml` string (for example, configs persisted before the `:vpn` upgrade).
     */
    fun buildFallbackToml(instanceId: String, c: JSONObject): String {
        val sb = StringBuilder()
        fun q(s: String): String = JSONObject.quote(s)
        fun strArr(key: String): List<String> {
            val a = c.optJSONArray(key) ?: return emptyList()
            return (0 until a.length()).mapNotNull { a.optString(it, "").trim().ifEmpty { null } }
        }
        val instName = c.optString("instanceName", "net-1")
        val hostname = c.optString("hostname", "android")
        val dhcp = c.optBoolean("dhcp", true)
        val ipv4 = c.optString("virtualIpv4", "").trim()
        val prefix = c.optInt("networkLength", 24)
        val listeners = strArr("listenerUrls")
        val peers = strArr("peerUrls")
        val exitNodes = strArr("exitNodes")
        val manualRoutes = strArr("manualRoutes")
        val socks5 = c.optString("socks5Proxy", "").trim()
        val mapped = strArr("mappedListeners")
        val stun = strArr("stunServers")
        val proxyCidrs = strArr("proxyCidrs")

        sb.appendLine("instance_name = ${q(instName)}")
        sb.appendLine("instance_id = ${q(instanceId)}")
        sb.appendLine("hostname = ${q(hostname)}")
        sb.appendLine("dhcp = $dhcp")
        if (!dhcp && ipv4.isNotEmpty()) {
            sb.appendLine("ipv4 = ${q("$ipv4/$prefix")}")
        }
        sb.appendLine("listeners = [${listeners.joinToString(", ") { q(it) }}]")
        if (exitNodes.isNotEmpty()) {
            sb.appendLine("exit_nodes = [${exitNodes.joinToString(", ") { q(it) }}]")
        }
        if (manualRoutes.isNotEmpty()) {
            sb.appendLine("routes = [${manualRoutes.joinToString(", ") { q(it) }}]")
        }
        if (socks5.isNotEmpty()) {
            sb.appendLine("socks5_proxy = ${q(socks5)}")
        }
        if (mapped.isNotEmpty()) {
            sb.appendLine("mapped_listeners = [${mapped.joinToString(", ") { q(it) }}]")
        }
        if (stun.isNotEmpty()) {
            sb.appendLine("stun_servers = [${stun.joinToString(", ") { q(it) }}]")
        }
        for (p in peers) {
            sb.appendLine("\n[[peer]]\nuri = ${q(p)}")
        }
        for (cidr in proxyCidrs) {
            sb.appendLine("\n[[proxy_network]]\ncidr = ${q(cidr)}")
        }
        val forwards = c.optJSONArray("portForwards")
        if (forwards != null) {
            for (i in 0 until forwards.length()) {
                val f = forwards.optJSONObject(i) ?: continue
                sb.appendLine("\n[[port_forward]]")
                sb.appendLine("bind_addr = ${q(f.optString("local", ""))}")
                sb.appendLine("dst_addr = ${q(f.optString("remote", ""))}")
                sb.appendLine("proto = ${q(f.optString("proto", "tcp"))}")
            }
        }
        sb.appendLine("\n[network_identity]")
        sb.appendLine("network_name = ${q(c.optString("networkName", ""))}")
        sb.appendLine("network_secret = ${q(c.optString("networkSecret", ""))}")
        sb.appendLine("\n[flags]")
        sb.appendLine("enable_encryption = ${!c.optBoolean("disableEncryption", false)}")
        sb.appendLine("enable_ipv6 = ${!c.optBoolean("disableIpv6", false)}")
        sb.appendLine("latency_first = ${c.optBoolean("latencyFirst", false)}")
        sb.appendLine("multi_thread = ${c.optBoolean("multiThread", true)}")
        sb.appendLine("use_smoltcp = ${c.optBoolean("useSmoltcp", false)}")
        sb.appendLine("bind_device = ${c.optBoolean("bindDevice", true)}")
        sb.appendLine("no_tun = ${c.optBoolean("noTun", false)}")
        sb.appendLine("private_mode = ${c.optBoolean("enablePrivateMode", false)}")
        sb.appendLine("accept_dns = ${c.optBoolean("enableMagicDns", false)}")
        sb.appendLine("disable_p2p = ${c.optBoolean("disableP2p", false)}")
        sb.appendLine("p2p_only = ${c.optBoolean("p2pOnly", false)}")
        sb.appendLine("relay_all_peer_rpc = ${c.optBoolean("relayAllPeerRpc", false)}")
        sb.appendLine("enable_exit_node = ${c.optBoolean("enableExitNode", false)}")
        val algo = c.optString("encryptionAlgorithm", "").trim()
        if (algo.isNotEmpty()) sb.appendLine("encryption_algorithm = ${q(algo)}")
        if (c.optBoolean("enableKcpProxy", false)) sb.appendLine("enable_kcp_proxy = true")
        if (c.optBoolean("enableQuicProxy", false)) sb.appendLine("enable_quic_proxy = true")
        val mtu = c.optInt("mtu", 0)
        if (mtu > 0) sb.appendLine("mtu = $mtu")
        val devName = c.optString("devName", "").trim()
        if (devName.isNotEmpty()) sb.appendLine("dev_name = ${q(devName)}")
        return sb.toString()
    }
}
