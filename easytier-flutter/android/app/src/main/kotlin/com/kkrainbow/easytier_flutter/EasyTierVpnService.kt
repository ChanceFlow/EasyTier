package com.kkrainbow.easytier_flutter

import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.IpPrefix
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.RemoteCallbackList
import android.util.Log
import com.easytier.jni.EasyTierEventCallback
import com.easytier.jni.EasyTierJNI
import org.json.JSONArray
import org.json.JSONObject
import java.net.InetAddress
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max

data class VpnTunnelSpec(
    val ipv4Cidr: String,
    val routes: List<String>,
    val dns: List<String>,
    val mtu: Int,
    val ipv6Cidr: String?,
    val session: String,
    val instanceId: String? = null,
    val bypassLan: Boolean = true,
    val splitMode: String = "all",
    val disallowedApplications: List<String> = emptyList(),
    val allowedApplications: List<String> = emptyList(),
)

data class VpnOptions(
    val bypassLan: Boolean = true,
    val splitMode: String = "all",
    val splitPackages: List<String> = emptyList(),
) {
    companion object {
        fun fromJson(raw: String?): VpnOptions {
            if (raw.isNullOrBlank()) return VpnOptions()
            return try {
                val obj = JSONObject(raw)
                val pkgs = ArrayList<String>()
                val arr = obj.optJSONArray("splitTunnelPackages")
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        val s = arr.optString(i, "").trim()
                        if (s.isNotEmpty()) pkgs.add(s)
                    }
                }
                VpnOptions(
                    bypassLan = obj.optBoolean("bypassLan", true),
                    splitMode = obj.optString("splitTunnelMode", "all").ifBlank { "all" },
                    splitPackages = pkgs,
                )
            } catch (_: Throwable) {
                VpnOptions()
            }
        }
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("bypassLan", bypassLan)
        put("splitTunnelMode", splitMode)
        put("splitTunnelPackages", JSONArray(splitPackages))
    }
}

/**
 * EasyTier's independent `:vpn` process service (mirrors ClashMetaForAndroid
 * `TunService` & sing-box `BoxService`).
 *
 * Runs inside `android:process=":vpn"` with `libeasytier_android_jni.so`:
 *  - Owns the Rust core runtime (`EasyTierJNI`), config store, and TUN fd;
 *  - Drives connection, DHCP/static IP wait, route updates, live notification
 *    rate sampling, Config Server remote pushes, and `onRevoke` cleanup
 *    completely independently of the Flutter UI process;
 *  - Serves the UI process over [IEasyTierVpnService] AIDL when bound, so
 *    swiping or killing the Flutter UI reclaims UI memory without dropping a
 *    single packet in the tunnel.
 */
class EasyTierVpnService : VpnService() {

    companion object {
        private const val TAG = "EasyTierVpnService"

        const val ACTION_START = "com.kkrainbow.easytier_flutter.action.VPN_START"
        const val ACTION_BOOT_RESTORE = "com.kkrainbow.easytier_flutter.action.VPN_BOOT_RESTORE"
        const val ACTION_AUTO_TUNNEL = "com.kkrainbow.easytier_flutter.action.VPN_AUTO_TUNNEL"
        const val ACTION_TILE_TOGGLE = "com.kkrainbow.easytier_flutter.action.VPN_TILE_TOGGLE"
        const val ACTION_DISCONNECT = VpnNotification.ACTION_DISCONNECT

        const val EXTRA_INSTANCE_ID = "com.kkrainbow.easytier_flutter.extra.INSTANCE_ID"
        const val EXTRA_VPN_OPTIONS_JSON = "com.kkrainbow.easytier_flutter.extra.VPN_OPTIONS_JSON"

        const val DEFAULT_SESSION = "EasyTier"
        const val DEFAULT_MTU = 1300

        private const val HEARTBEAT_MS = 1_000L
        private const val STATIC_IP_TIMEOUT_MS = 8_000L
        private const val DHCP_IP_TIMEOUT_MS = 25_000L

        private val LAN_BYPASS_CIDRS = listOf(
            "10.0.0.0/8",
            "172.16.0.0/12",
            "192.168.0.0/16",
            "169.254.0.0/16",
            "224.0.0.0/4",
        )

        @Volatile
        var self: EasyTierVpnService? = null

        fun isTunnelOrCoreRunning(): Boolean {
            val s = self ?: return false
            return s.isForegroundService || s.activeInstanceId != null
        }

        fun transportOf(cm: ConnectivityManager?, network: Network?): String {
            if (cm == null || network == null) return "none"
            val caps = try {
                cm.getNetworkCapabilities(network)
            } catch (_: Throwable) {
                null
            } ?: return "other"
            return when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                else -> "other"
            }
        }
    }

    private data class TrafficSample(val atMs: Long, val rxBps: Long, val txBps: Long)

    private lateinit var configStore: VpnCoreConfigStore
    private val coreExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val callbacks = RemoteCallbackList<IEasyTierVpnCallback>()
    private val connectGeneration = AtomicInteger(0)

    @Volatile
    private var activeInstanceId: String? = null

    @Volatile
    private var activeInstanceName: String? = null

    @Volatile
    private var currentPhase: String = "stopped" // stopped|connecting|connected|degraded|error

    @Volatile
    private var connectError: String? = null

    @Volatile
    private var isConnecting = false

    @Volatile
    private var isDisconnecting = false

    @Volatile
    private var isForegroundService = false

    @Volatile
    private var currentVpnOptions = VpnOptions()

    @Volatile
    private var establishedSpec: VpnTunnelSpec? = null

    private var tunFd: Int = -1
    private var connectedAtMs: Long = 0L
    private var prevRxBytes: Long = -1L
    private var prevTxBytes: Long = -1L
    private var prevSampleMs: Long = 0L
    private var lastRxBps: Long = 0L
    private var lastTxBps: Long = 0L
    private val history = ArrayDeque<TrafficSample>(64)

    @Volatile
    private var lastCachedRawInfo: JSONObject? = null

    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastDefaultNetworkHandle: Long? = null
    private var lastTransport: String = "none"

    private val ipSignalLock = Object()
    private var ipSignalTick = 0

    private val nativeEventCallback = object : EasyTierEventCallback {
        override fun onEvent(eventJson: String) {
            try {
                val obj = JSONObject(eventJson)
                val ev = obj.optString("event", "")
                if (ev == "dhcp_ip_changed" || ev == "proxy_cidrs_updated" || ev == "tun_device_ready") {
                    synchronized(ipSignalLock) {
                        ipSignalTick++
                        ipSignalLock.notifyAll()
                    }
                    if (ev == "dhcp_ip_changed" || ev == "proxy_cidrs_updated") {
                        mainHandler.post { tickHeartbeat() }
                    }
                } else if (ev == "connection_error") {
                    synchronized(ipSignalLock) {
                        ipSignalTick++
                        ipSignalLock.notifyAll()
                    }
                }
            } catch (_: Throwable) {
            }
            broadcastCoreEvent(eventJson)
        }
    }

    private val configServerCallback = object : EasyTierEventCallback {
        override fun onEvent(eventJson: String) {
            val wrapped = try {
                JSONObject(eventJson).put("source", "config_server").toString()
            } catch (_: Throwable) {
                eventJson
            }
            broadcastCoreEvent(wrapped)
        }
    }

    private val heartbeatRunnable = object : Runnable {
        override fun run() {
            if (activeInstanceId == null && !isConnecting) return
            coreExecutor.execute { tickHeartbeat() }
            mainHandler.postDelayed(this, HEARTBEAT_MS)
        }
    }

    override fun onCreate() {
        super.onCreate()
        self = this
        configStore = VpnCoreConfigStore(applicationContext)
        configStore.load()
        currentVpnOptions = VpnStateStore.loadVpnOptions(this)
        try {
            EasyTierJNI.setInstanceEventCallback(nativeEventCallback)
        } catch (t: Throwable) {
            Log.e(TAG, "failed to register JNI event callback", t)
        }
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        when (action) {
            ACTION_DISCONNECT -> {
                VpnStateStore.clearDesired(this)
                coreExecutor.execute { stopActiveInternal("user", stopService = true) }
                return START_NOT_STICKY
            }
            ACTION_START -> {
                val id = intent.getStringExtra(EXTRA_INSTANCE_ID)
                val optsJson = intent.getStringExtra(EXTRA_VPN_OPTIONS_JSON)
                if (!optsJson.isNullOrBlank()) {
                    currentVpnOptions = VpnOptions.fromJson(optsJson)
                    VpnStateStore.saveVpnOptions(this, currentVpnOptions)
                }
                enterForeground(VpnNotification.State(connected = false))
                if (id != null) {
                    startConnectAsync(id, currentVpnOptions)
                } else {
                    stopSelfSafely()
                    return START_NOT_STICKY
                }
                return START_STICKY
            }
            ACTION_TILE_TOGGLE -> {
                if (isForegroundService || activeInstanceId != null) {
                    VpnStateStore.clearDesired(this)
                    coreExecutor.execute { stopActiveInternal("user", stopService = true) }
                    return START_NOT_STICKY
                }
                return handleRestoreStart(allowAutoBoot = true)
            }
            ACTION_BOOT_RESTORE -> {
                return handleRestoreStart(allowAutoBoot = true)
            }
            ACTION_AUTO_TUNNEL -> {
                return handleAutoTunnelStart()
            }
            null, SERVICE_INTERFACE -> {
                return handleRestoreStart(allowAutoBoot = false)
            }
            else -> return START_NOT_STICKY
        }
    }

    private fun handleRestoreStart(allowAutoBoot: Boolean): Int {
        enterForeground(VpnNotification.State(connected = false, reconnecting = true))
        val targetId = if (allowAutoBoot) {
            VpnStateStore.loadAutoBootInstanceId(this)
        } else {
            VpnStateStore.loadDesiredInstanceId(this)
        }
        configStore.load()
        val entry = targetId?.let { configStore.get(it) } ?: configStore.all().firstOrNull()
        if (targetId == null || entry == null || prepare(this) != null) {
            VpnStateStore.clearDesired(this)
            stopSelfSafely()
            return START_NOT_STICKY
        }
        currentVpnOptions = VpnStateStore.loadVpnOptions(this)
        startConnectAsync(entry.id, currentVpnOptions)
        return START_STICKY
    }

    private fun handleAutoTunnelStart(): Int {
        enterForeground(VpnNotification.State(connected = false, reconnecting = true))
        configStore.load()
        val entries = configStore.all()
        val targetId = VpnStateStore.loadLastInstanceId(this)
            ?.takeIf { id -> entries.any { it.id == id } }
            ?: entries.firstOrNull()?.id
        if (targetId == null || prepare(this) != null) {
            stopSelfSafely()
            return START_NOT_STICKY
        }
        if (isForegroundService && activeInstanceId == targetId) {
            return START_STICKY
        }
        currentVpnOptions = VpnStateStore.loadVpnOptions(this)
        startConnectAsync(targetId, currentVpnOptions)
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        // `:vpn` lives in its own lightweight process; swiping UI never stops it.
        Log.i(TAG, "UI task removed from recents; :vpn process keeps running")
    }

    override fun onRevoke() {
        Log.i(TAG, "VPN slot revoked by Android")
        VpnStateStore.clearDesired(this)
        coreExecutor.execute { stopActiveInternal("revoked", stopService = true) }
        super.onRevoke()
    }

    override fun onDestroy() {
        Log.d(TAG, ":vpn service destroying")
        mainHandler.removeCallbacks(heartbeatRunnable)
        unregisterNetworkMonitor()
        try {
            EasyTierJNI.clearInstanceEventCallback()
        } catch (_: Throwable) {
        }
        closeTunFd()
        callbacks.kill()
        if (self === this) self = null
        super.onDestroy()
    }

    private fun startConnectAsync(instanceId: String, options: VpnOptions) {
        val gen = connectGeneration.incrementAndGet()
        isConnecting = true
        isDisconnecting = false
        connectError = null
        currentPhase = "connecting"
        currentVpnOptions = options
        VpnStateStore.saveVpnOptions(this, options)
        broadcastStateSnapshot()

        coreExecutor.execute {
            connectWorker(gen, instanceId, options)
        }
    }

    private fun connectWorker(gen: Int, instanceId: String, options: VpnOptions) {
        var startedName: String? = null
        try {
            configStore.load()
            val entry = configStore.get(instanceId)
                ?: throw IllegalStateException("Unknown network configuration: $instanceId")
            val cfg = entry.config
            val instName = cfg.optString("instanceName", "").ifBlank { entry.id }
            val networkName = cfg.optString("networkName", instName)
            val noTun = cfg.optBoolean("noTun", false)
            val dhcp = cfg.optBoolean("dhcp", true)

            if (!noTun && prepare(this) != null) {
                throw IllegalStateException("VPN permission was not granted.")
            }

            // Tear down any previous running core/tunnel first.
            val prevName = activeInstanceName
            if (prevName != null && prevName != instName) {
                try {
                    EasyTierJNI.deleteNetworkInstance(prevName)
                } catch (_: Throwable) {
                }
            }
            closeTunFd()
            establishedSpec = null
            resetTrafficState()

            if (gen != connectGeneration.get()) return

            val runningMap = listRunningMap()
            val existingRunningId = runningMap[instName]
            if (existingRunningId != null) {
                val info = collectInfosMap()[instName]
                val healthy = info != null && info.optBoolean("running", false) &&
                    info.optString("error_msg", "").isEmpty()
                if (!healthy) {
                    try {
                        EasyTierJNI.deleteNetworkInstance(instName)
                    } catch (_: Throwable) {
                    }
                }
            }

            if (!listRunningMap().containsKey(instName)) {
                val rc = EasyTierJNI.runNetworkInstance(entry.toml)
                if (rc != 0) {
                    val err = EasyTierJNI.getLastError() ?: "runNetworkInstance failed"
                    if (!err.lowercase().contains("already exists")) {
                        throw IllegalStateException(err)
                    }
                }
            }
            startedName = instName
            activeInstanceId = entry.id
            activeInstanceName = instName

            if (gen != connectGeneration.get()) {
                try {
                    EasyTierJNI.deleteNetworkInstance(instName)
                } catch (_: Throwable) {
                }
                return
            }

            if (!noTun) {
                val readyInfo = waitForVirtualIp(gen, instName, dhcp)
                    ?: throw IllegalStateException(
                        connectError ?: if (dhcp) {
                            "Timed out waiting for a DHCP virtual IP from peers."
                        } else {
                            "The core did not report a virtual IP; cannot start the Android tunnel."
                        },
                    )
                if (gen != connectGeneration.get()) return

                val spec = buildSpec(entry, readyInfo, options)
                    ?: throw IllegalStateException("The core did not report a valid virtual IP.")
                val pfd = establishTun(spec)
                tunFd = pfd.detachFd()
                establishedSpec = spec
                val fdRc = EasyTierJNI.setTunFd(instName, tunFd)
                if (fdRc != 0) {
                    throw IllegalStateException(EasyTierJNI.getLastError() ?: "setTunFd failed")
                }
                VpnStateStore.saveDesiredInstance(this, entry.id, networkName, spec.ipv4Cidr)
                registerNetworkMonitor()
            } else {
                VpnStateStore.saveDesiredInstance(this, entry.id, networkName, "0.0.0.0/32")
            }

            if (gen != connectGeneration.get()) return
            isConnecting = false
            connectedAtMs = System.currentTimeMillis()
            tickHeartbeat()
            mainHandler.removeCallbacks(heartbeatRunnable)
            mainHandler.postDelayed(heartbeatRunnable, HEARTBEAT_MS)
            EasyTierVpnTileService.requestStateUpdate(this)
        } catch (t: Throwable) {
            if (gen != connectGeneration.get()) return
            val message = t.message ?: t.javaClass.simpleName
            Log.e(TAG, "connect failed: $message", t)
            isConnecting = false
            connectError = message
            currentPhase = "error"
            VpnStateStore.clearDesired(this)
            closeTunFd()
            establishedSpec = null
            if (startedName != null) {
                try {
                    EasyTierJNI.deleteNetworkInstance(startedName)
                } catch (_: Throwable) {
                }
            }
            activeInstanceName = null
            stopForegroundSafely()
            broadcastStateSnapshot()
            EasyTierVpnTileService.requestStateUpdate(this)
        }
    }

    private fun waitForVirtualIp(gen: Int, instName: String, dhcp: Boolean): JSONObject? {
        val timeoutMs = if (dhcp) DHCP_IP_TIMEOUT_MS else STATIC_IP_TIMEOUT_MS
        val deadline = System.currentTimeMillis() + timeoutMs
        val startupGraceDeadline = System.currentTimeMillis() + 3_000L
        while (gen == connectGeneration.get()) {
            val info = collectInfosMap()[instName]
            if (info != null) {
                lastCachedRawInfo = info
                val err = info.optString("error_msg", "").trim()
                if (err.isNotEmpty()) {
                    connectError = err
                    return null
                }
                val running = info.optBoolean("running", false)
                val ipPair = extractMyIpv4(info)
                if (ipPair != null) return info
                if (!running && System.currentTimeMillis() > startupGraceDeadline) {
                    return null
                }
            }
            val remaining = deadline - System.currentTimeMillis()
            if (remaining <= 0) return null
            val waitMs = minOf(200L, remaining)
            val tickBefore: Int
            synchronized(ipSignalLock) {
                tickBefore = ipSignalTick
                try {
                    ipSignalLock.wait(waitMs)
                } catch (_: InterruptedException) {
                }
            }
            if (tickBefore != ipSignalTick) continue
        }
        return null
    }

    private fun stopActiveInternal(reason: String, stopService: Boolean) {
        connectGeneration.incrementAndGet()
        synchronized(ipSignalLock) {
            ipSignalTick++
            ipSignalLock.notifyAll()
        }
        isConnecting = false
        isDisconnecting = true
        mainHandler.removeCallbacks(heartbeatRunnable)
        unregisterNetworkMonitor()
        closeTunFd()
        establishedSpec = null

        val name = activeInstanceName
        if (name != null) {
            try {
                EasyTierJNI.deleteNetworkInstance(name)
            } catch (t: Throwable) {
                Log.w(TAG, "deleteNetworkInstance($name) failed: ${t.message}")
            }
        }
        // Ensure no lingering core instances remain if name drifted.
        for (runningName in listRunningMap().keys) {
            try {
                EasyTierJNI.deleteNetworkInstance(runningName)
            } catch (_: Throwable) {
            }
        }
        activeInstanceName = null
        activeInstanceId = null
        lastCachedRawInfo = null
        resetTrafficState()

        currentPhase = if (reason == "revoked" || reason == "error") "error" else "stopped"
        connectError = when (reason) {
            "revoked" -> "The system VPN slot was taken by another app. Reconnect to restore it."
            "error" -> connectError ?: "The background VPN tunnel failed."
            else -> null
        }

        isDisconnecting = false
        if (stopService) {
            stopSelfSafely()
        } else {
            stopForegroundSafely()
        }
        broadcastStateSnapshot()
        EasyTierVpnTileService.requestStateUpdate(this)
    }

    private fun tickHeartbeat() {
        val instId = activeInstanceId ?: return
        val instName = activeInstanceName ?: return
        val entry = configStore.get(instId)
        val info = collectInfosMap()[instName] ?: return
        lastCachedRawInfo = info

        val running = info.optBoolean("running", false)
        val err = info.optString("error_msg", "").trim()
        if (!running || err.isNotEmpty()) {
            connectError = err.ifEmpty { "Core instance stopped unexpectedly." }
            VpnStateStore.clearDesired(this)
            stopActiveInternal("error", stopService = true)
            return
        }

        val now = System.currentTimeMillis()
        var rxTotal = 0L
        var txTotal = 0L
        val pairs = info.optJSONArray("peer_route_pairs")
        if (pairs != null) {
            for (i in 0 until pairs.length()) {
                val peer = pairs.optJSONObject(i)?.optJSONObject("peer") ?: continue
                val conns = peer.optJSONArray("conns") ?: continue
                for (j in 0 until conns.length()) {
                    val conn = conns.optJSONObject(j) ?: continue
                    if (conn.optBoolean("is_closed", false)) continue
                    val stats = conn.optJSONObject("stats") ?: continue
                    rxTotal += stats.optLong("rx_bytes", 0L)
                    txTotal += stats.optLong("tx_bytes", 0L)
                }
            }
        }
        val elapsedMs = if (prevSampleMs > 0L) now - prevSampleMs else 0L
        val rxBps = if (elapsedMs >= 200L && prevRxBytes >= 0L) {
            max(0L, ((rxTotal - prevRxBytes) * 1000L) / elapsedMs)
        } else 0L
        val txBps = if (elapsedMs >= 200L && prevTxBytes >= 0L) {
            max(0L, ((txTotal - prevTxBytes) * 1000L) / elapsedMs)
        } else 0L
        prevRxBytes = rxTotal
        prevTxBytes = txTotal
        prevSampleMs = now
        lastRxBps = rxBps
        lastTxBps = txBps

        history.addLast(TrafficSample(now, rxBps, txBps))
        while (history.size > 60) history.removeFirst()

        val ipPair = extractMyIpv4(info)
        val relayOnly = isRelayOnly(info)
        currentPhase = when {
            ipPair == null -> "connecting"
            relayOnly -> "degraded"
            else -> "connected"
        }

        val noTun = entry?.config?.optBoolean("noTun", false) ?: false
        if (!noTun && entry != null && ipPair != null) {
            val desired = buildSpec(entry, info, currentVpnOptions)
            if (desired != null && desired != establishedSpec) {
                try {
                    closeTunFd()
                    val pfd = establishTun(desired)
                    tunFd = pfd.detachFd()
                    establishedSpec = desired
                    EasyTierJNI.setTunFd(instName, tunFd)
                    Log.i(TAG, "re-established TUN in-place for updated routes/IP")
                } catch (t: Throwable) {
                    Log.w(TAG, "hot TUN reconcile failed: ${t.message}")
                }
            }
        }

        if (isForegroundService) {
            VpnNotification.notify(
                this,
                VpnNotification.State(
                    connected = currentPhase == "connected" || currentPhase == "degraded",
                    rxBps = rxBps.toDouble(),
                    txBps = txBps.toDouble(),
                    stale = false,
                ),
            )
        }
        broadcastStateSnapshot()
    }

    private fun buildSpec(
        entry: VpnCoreConfigStore.StoredEntry,
        info: JSONObject,
        options: VpnOptions,
    ): VpnTunnelSpec? {
        val ipPair = extractMyIpv4(info) ?: return null
        val ip = ipPair.first
        val prefix = ipPair.second
        val cfg = entry.config
        val routes = linkedSetOf<String>()
        if (prefix in 1..31) {
            maskedCidr(ip, prefix)?.let { routes.add(it) }
        }
        val myPeerId = info.optJSONObject("my_node_info")?.optLong("peer_id", -1L) ?: -1L
        val pairs = info.optJSONArray("peer_route_pairs")
        if (pairs != null) {
            for (i in 0 until pairs.length()) {
                val route = pairs.optJSONObject(i)?.optJSONObject("route") ?: continue
                if (myPeerId >= 0L && route.optLong("peer_id", -2L) == myPeerId) continue
                val cidrs = route.optJSONArray("proxy_cidrs") ?: continue
                for (j in 0 until cidrs.length()) {
                    val norm = normalizeCidr(cidrs.optString(j, ""))
                    if (norm != null) routes.add(norm)
                }
            }
        }
        val manualRoutes = cfg.optJSONArray("manualRoutes")
        if (manualRoutes != null) {
            for (i in 0 until manualRoutes.length()) {
                normalizeCidr(manualRoutes.optString(i, ""))?.let { routes.add(it) }
            }
        }
        val exitNodes = cfg.optJSONArray("exitNodes")
        if (exitNodes != null && exitNodes.length() > 0) {
            routes.add("0.0.0.0/0")
        }
        val magicDns = cfg.optBoolean("enableMagicDns", false)
        if (magicDns) {
            routes.add("100.100.100.101/32")
        }

        val disableIpv6 = cfg.optBoolean("disableIpv6", false)
        val mtu = cfg.optInt("mtu", DEFAULT_MTU).takeIf { it > 0 } ?: DEFAULT_MTU
        val session = cfg.optString("networkName", DEFAULT_SESSION).ifBlank { DEFAULT_SESSION }

        return VpnTunnelSpec(
            ipv4Cidr = "$ip/$prefix",
            routes = routes.sorted(),
            dns = if (magicDns) listOf("100.100.100.101") else emptyList(),
            mtu = mtu,
            ipv6Cidr = if (disableIpv6) null else "fd00::1/128",
            session = session,
            instanceId = entry.id,
            bypassLan = options.bypassLan,
            splitMode = options.splitMode,
            disallowedApplications = if (options.splitMode == "exclude") options.splitPackages else emptyList(),
            allowedApplications = if (options.splitMode == "include") options.splitPackages else emptyList(),
        )
    }

    private fun establishTun(spec: VpnTunnelSpec): ParcelFileDescriptor {
        val builder = Builder()
            .setSession(spec.session)
            .setMtu(spec.mtu)
            .setBlocking(false)

        builder.addAddress(spec.ipv4Cidr.ipPart(), spec.ipv4Cidr.prefixPart())
        spec.ipv6Cidr?.let { builder.addAddress(it.ipPart(), it.prefixPart()) }

        for (route in spec.routes) {
            try {
                builder.addRoute(route.ipPart(), route.prefixPart())
            } catch (t: Throwable) {
                Log.w(TAG, "skipping invalid route $route", t)
            }
        }

        if (spec.bypassLan &&
            spec.routes.any { it.trim() == "0.0.0.0/0" } &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
        ) {
            val nonDefault = spec.routes.filter { it.trim() != "0.0.0.0/0" }
            for (lan in LAN_BYPASS_CIDRS) {
                if (nonDefault.any { it.trim() == lan }) continue
                try {
                    builder.excludeRoute(
                        IpPrefix(InetAddress.getByName(lan.ipPart()), lan.prefixPart()),
                    )
                } catch (t: Throwable) {
                    Log.w(TAG, "could not exclude LAN CIDR $lan", t)
                }
            }
        }

        for (server in spec.dns) {
            builder.addDnsServer(server)
        }

        if (spec.splitMode == "include" && spec.allowedApplications.isNotEmpty()) {
            var added = false
            for (app in spec.allowedApplications) {
                if (app == packageName) continue
                try {
                    builder.addAllowedApplication(app)
                    added = true
                } catch (_: Throwable) {
                }
            }
            if (!added) excludeSelf(builder)
        } else {
            excludeSelf(builder)
            if (spec.splitMode == "exclude") {
                for (app in spec.disallowedApplications) {
                    if (app == packageName) continue
                    try {
                        builder.addDisallowedApplication(app)
                    } catch (_: Throwable) {
                    }
                }
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        return builder.establish()
            ?: throw IllegalStateException("VpnService.establish() returned null")
    }

    private fun excludeSelf(builder: Builder) {
        try {
            builder.addDisallowedApplication(packageName)
        } catch (_: Throwable) {
        }
    }

    private fun enterForeground(state: VpnNotification.State) {
        VpnNotification.ensureChannel(this)
        val notification = VpnNotification.build(this, state)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                VpnNotification.NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(VpnNotification.NOTIFICATION_ID, notification)
        }
        isForegroundService = true
    }

    private fun stopForegroundSafely() {
        isForegroundService = false
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Throwable) {
        }
    }

    private fun stopSelfSafely() {
        stopForegroundSafely()
        try {
            stopSelf()
        } catch (_: Throwable) {
        }
    }

    private fun closeTunFd() {
        val fd = tunFd
        tunFd = -1
        if (fd >= 0) {
            try {
                ParcelFileDescriptor.adoptFd(fd).close()
            } catch (_: Throwable) {
            }
        }
    }

    private fun resetTrafficState() {
        connectedAtMs = 0L
        prevRxBytes = -1L
        prevTxBytes = -1L
        prevSampleMs = 0L
        lastRxBps = 0L
        lastTxBps = 0L
        history.clear()
    }

    private fun registerNetworkMonitor() {
        if (networkCallback != null) return
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val initial = cm.activeNetwork
        lastDefaultNetworkHandle = initial?.networkHandle
        lastTransport = transportOf(cm, initial)
        updateUnderlyingNetwork(initial)

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val handle = network.networkHandle
                val previous = lastDefaultNetworkHandle
                lastDefaultNetworkHandle = handle
                lastTransport = transportOf(cm, network)
                updateUnderlyingNetwork(network)
                if (previous != null && previous != handle) {
                    handleAutoTunnelDisconnectIfNeeded(lastTransport)
                    broadcastCoreEvent(
                        JSONObject().apply {
                            put("event", "network_changed")
                            put("transport", lastTransport)
                        }.toString(),
                    )
                }
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val next = transportOf(cm, network)
                if (next != lastTransport) {
                    lastTransport = next
                    updateUnderlyingNetwork(network)
                    handleAutoTunnelDisconnectIfNeeded(next)
                    broadcastCoreEvent(
                        JSONObject().apply {
                            put("event", "network_changed")
                            put("transport", next)
                        }.toString(),
                    )
                }
            }

            override fun onLost(network: Network) {
                if (lastDefaultNetworkHandle == network.networkHandle) {
                    val current = cm.activeNetwork
                    lastDefaultNetworkHandle = current?.networkHandle
                    lastTransport = transportOf(cm, current)
                    updateUnderlyingNetwork(current)
                    broadcastCoreEvent(
                        JSONObject().apply {
                            put("event", "network_changed")
                            put("transport", lastTransport)
                        }.toString(),
                    )
                }
            }
        }
        try {
            cm.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (_: Throwable) {
        }
    }

    private fun handleAutoTunnelDisconnectIfNeeded(transport: String) {
        val rule = VpnStateStore.getAutoTunnelRule(this)
        if (rule == "cellularOnly" && (transport == "wifi" || transport == "ethernet")) {
            Log.i(TAG, "Auto-tunnel (:vpn): on $transport, stopping tunnel")
            VpnStateStore.clearDesired(this)
            coreExecutor.execute { stopActiveInternal("user", stopService = true) }
        }
    }

    private fun updateUnderlyingNetwork(network: Network?) {
        if (tunFd < 0) return
        try {
            setUnderlyingNetworks(network?.let { arrayOf(it) })
        } catch (_: Throwable) {
        }
    }

    private fun unregisterNetworkMonitor() {
        val cb = networkCallback ?: return
        networkCallback = null
        lastDefaultNetworkHandle = null
        lastTransport = "none"
        try {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb)
        } catch (_: Throwable) {
        }
    }

    private fun broadcastCoreEvent(json: String) {
        val n = callbacks.beginBroadcast()
        for (i in 0 until n) {
            try {
                callbacks.getBroadcastItem(i).onCoreEvent(json)
            } catch (_: Throwable) {
            }
        }
        callbacks.finishBroadcast()
    }

    private fun broadcastStateSnapshot() {
        val snapshot = buildStatusJson(activeInstanceId ?: "")
        val n = callbacks.beginBroadcast()
        for (i in 0 until n) {
            try {
                callbacks.getBroadcastItem(i).onStateChanged(snapshot)
            } catch (_: Throwable) {
            }
        }
        callbacks.finishBroadcast()
    }

    private fun listRunningMap(): Map<String, String> {
        val raw = try {
            EasyTierJNI.listInstances(64)
        } catch (_: Throwable) {
            null
        } ?: return emptyMap()
        return try {
            val obj = JSONObject(raw)
            val map = LinkedHashMap<String, String>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                map[k] = obj.optString(k, k)
            }
            map
        } catch (_: Throwable) {
            emptyMap()
        }
    }

    private fun collectInfosMap(): Map<String, JSONObject> {
        val raw = try {
            EasyTierJNI.collectNetworkInfos(64)
        } catch (_: Throwable) {
            null
        } ?: return emptyMap()
        return try {
            val root = JSONObject(raw)
            val inner = root.optJSONObject("map") ?: root
            val map = LinkedHashMap<String, JSONObject>()
            val keys = inner.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                inner.optJSONObject(k)?.let { map[k] = it }
            }
            map
        } catch (_: Throwable) {
            emptyMap()
        }
    }

    private fun buildStatusJson(requestedId: String): String {
        val runningId = activeInstanceId
        val isMatch = requestedId.isEmpty() || requestedId == runningId
        val obj = JSONObject()
        obj.put("requestedId", requestedId)
        obj.put("activeInstanceId", runningId ?: JSONObject.NULL)
        obj.put("isConnecting", isConnecting && isMatch)
        obj.put("isDisconnecting", isDisconnecting)
        obj.put("isAlwaysOn", isAlwaysOnCompat())
        obj.put("isLockdownEnabled", isLockdownCompat())
        obj.put("connectError", if (isMatch) connectError ?: JSONObject.NULL else JSONObject.NULL)

        if (isMatch && runningId != null) {
            obj.put("phase", currentPhase)
            obj.put("rxBps", lastRxBps)
            obj.put("txBps", lastTxBps)
            val uptimeMs = if (connectedAtMs > 0L) max(0L, System.currentTimeMillis() - connectedAtMs) else 0L
            obj.put("uptimeMs", uptimeMs)
            val histArr = JSONArray()
            for (s in history) {
                histArr.put(
                    JSONObject().apply {
                        put("atMs", s.atMs)
                        put("rxBps", s.rxBps)
                        put("txBps", s.txBps)
                    },
                )
            }
            obj.put("history", histArr)
            val name = activeInstanceName
            val liveInfo = if (name != null) (collectInfosMap()[name] ?: lastCachedRawInfo) else lastCachedRawInfo
            if (liveInfo != null) {
                obj.put("rawRunningInfo", liveInfo)
            }
        } else {
            obj.put("phase", if (isMatch) currentPhase else "stopped")
            obj.put("rxBps", 0L)
            obj.put("txBps", 0L)
            obj.put("uptimeMs", 0L)
            obj.put("history", JSONArray())
        }
        return obj.toString()
    }

    private fun isAlwaysOnCompat(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try { isAlwaysOn } catch (_: Throwable) { false }
        } else false

    private fun isLockdownCompat(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try { isLockdownEnabled } catch (_: Throwable) { false }
        } else false

    // ---------------------------------------------------------------------
    // AIDL Binder Implementation
    // ---------------------------------------------------------------------

    private val binder = object : IEasyTierVpnService.Stub() {
        override fun registerCallback(cb: IEasyTierVpnCallback?) {
            if (cb != null) callbacks.register(cb)
        }

        override fun unregisterCallback(cb: IEasyTierVpnCallback?) {
            if (cb != null) callbacks.unregister(cb)
        }

        override fun getCoreVersion(): String = try {
            EasyTierJNI.getVersion()?.ifBlank { null } ?: "2.6.4-jni"
        } catch (_: Throwable) {
            "2.6.4-jni"
        }

        override fun getConfigStoreInfoJson(): String = JSONObject().apply {
            put("path", configStore.storePath ?: JSONObject.NULL)
            put("warning", configStore.storageWarning ?: JSONObject.NULL)
        }.toString()

        override fun listInstancesJson(): String {
            val saved = configStore.all().ifEmpty { configStore.load() }
            val running = listRunningMap()
            val arr = JSONArray()
            val seenNames = HashSet<String>()
            for (entry in saved) {
                val instName = entry.config.optString("instanceName", "")
                seenNames.add(instName)
                val enabled = running.containsKey(instName) || entry.id == activeInstanceId
                arr.put(
                    JSONObject().apply {
                        put("id", entry.id)
                        put("config", entry.config)
                        put("enabled", enabled)
                        put("source", "user")
                    },
                )
            }
            for ((name, id) in running) {
                if (seenNames.contains(name)) continue
                arr.put(
                    JSONObject().apply {
                        put("id", id)
                        put("config", JSONObject().apply {
                            put("instanceName", name)
                            put("hostname", name)
                            put("networkName", "")
                        })
                        put("enabled", true)
                        put("source", "web")
                    },
                )
            }
            return arr.toString()
        }

        override fun saveConfigJson(instanceId: String?, configJson: String, toml: String?): String {
            val obj = JSONObject(configJson)
            val saved = configStore.upsert(instanceId, obj, toml)
            return JSONObject().apply {
                put("id", saved.id)
                put("warning", configStore.storageWarning ?: JSONObject.NULL)
            }.toString()
        }

        override fun deleteInstance(id: String) {
            val removed = configStore.delete(id)
            if (activeInstanceId == id) {
                VpnStateStore.clearDesired(this@EasyTierVpnService)
                coreExecutor.execute { stopActiveInternal("user", stopService = true) }
            } else if (removed != null) {
                val instName = removed.config.optString("instanceName", "")
                if (instName.isNotEmpty() && listRunningMap().containsKey(instName)) {
                    coreExecutor.execute {
                        try { EasyTierJNI.deleteNetworkInstance(instName) } catch (_: Throwable) {}
                    }
                }
            }
        }

        override fun validateToml(toml: String): String? {
            return try {
                val rc = EasyTierJNI.parseConfig(toml)
                if (rc == 0) null else (EasyTierJNI.getLastError() ?: "Invalid configuration")
            } catch (t: Throwable) {
                t.message ?: "Invalid configuration"
            }
        }

        override fun parseConfigToJson(toml: String): String? =
            EasyTierJNI.parseConfigToJson(toml)

        override fun connectInstance(instanceId: String, vpnOptionsJson: String?) {
            val opts = VpnOptions.fromJson(vpnOptionsJson)
            currentVpnOptions = opts
            VpnStateStore.saveVpnOptions(this@EasyTierVpnService, opts)
            mainHandler.post {
                enterForeground(VpnNotification.State(connected = false))
            }
            startConnectAsync(instanceId, opts)
        }

        override fun cancelConnect() {
            VpnStateStore.clearDesired(this@EasyTierVpnService)
            coreExecutor.execute { stopActiveInternal("user", stopService = true) }
        }

        override fun disconnect() {
            VpnStateStore.clearDesired(this@EasyTierVpnService)
            coreExecutor.execute { stopActiveInternal("user", stopService = true) }
        }

        override fun collectStatusJson(instanceId: String): String =
            buildStatusJson(instanceId)

        override fun updateVpnOptionsJson(vpnOptionsJson: String?) {
            val next = VpnOptions.fromJson(vpnOptionsJson)
            currentVpnOptions = next
            VpnStateStore.saveVpnOptions(this@EasyTierVpnService, next)
            if (activeInstanceId != null && !isConnecting) {
                coreExecutor.execute { tickHeartbeat() }
            }
        }

        override fun startConfigServer(
            url: String,
            hostname: String?,
            machineId: String,
            secureMode: Boolean,
        ) {
            try { EasyTierJNI.stopConfigServerClient() } catch (_: Throwable) {}
            if (url.isBlank()) return
            val rc = EasyTierJNI.startConfigServerClient(
                url.trim(),
                hostname?.takeIf { it.isNotBlank() },
                machineId.trim(),
                secureMode,
                configServerCallback,
            )
            if (rc != 0) {
                throw IllegalStateException(EasyTierJNI.getLastError() ?: "startConfigServerClient failed")
            }
        }

        override fun stopConfigServer() {
            try { EasyTierJNI.stopConfigServerClient() } catch (_: Throwable) {}
        }

        override fun isConfigServerConnected(): Boolean = try {
            EasyTierJNI.isConfigServerClientConnected()
        } catch (_: Throwable) {
            false
        }

        override fun dumpRoute(instanceId: String): String {
            val name = configStore.get(instanceId)?.config?.optString("instanceName")
                ?: activeInstanceName
                ?: return ""
            val payload = JSONObject().apply {
                put(
                    "instance",
                    JSONObject().apply {
                        put("instance_selector", JSONObject().apply { put("name", name) })
                    },
                )
            }.toString()
            val raw = EasyTierJNI.callJsonRpc(
                "api.instance.PeerManageRpcService",
                "dump_route",
                null,
                payload,
            ) ?: return ""
            return try {
                JSONObject(raw).optString("result", raw)
            } catch (_: Throwable) {
                raw
            }
        }

        override fun setCoreLogLevel(level: String) {
            val protoLevel = when (level.trim().lowercase()) {
                "off", "disabled" -> 0
                "error" -> 1
                "warn", "warning" -> 2
                "debug" -> 4
                "trace" -> 5
                else -> 3
            }
            try {
                EasyTierJNI.callJsonRpc(
                    "api.logger.LoggerRpcService",
                    "set_logger_config",
                    null,
                    JSONObject().apply { put("level", protoLevel) }.toString(),
                )
            } catch (_: Throwable) {
            }
        }

        override fun setAutoStartOnBoot(enabled: Boolean) {
            VpnStateStore.setAutoStartOnBoot(this@EasyTierVpnService, enabled)
        }

        override fun isAutoStartOnBoot(): Boolean =
            VpnStateStore.isAutoStartOnBoot(this@EasyTierVpnService)

        override fun setAutoTunnelRule(rule: String) {
            VpnStateStore.setAutoTunnelRule(this@EasyTierVpnService, rule)
            AutoTunnelJobService.syncSchedule(this@EasyTierVpnService, rule)
        }

        override fun getVpnStatusJson(): String {
            val spec = establishedSpec
            return JSONObject().apply {
                put("running", tunFd >= 0 && spec != null)
                put("ipv4Cidr", spec?.ipv4Cidr ?: JSONObject.NULL)
                put("ipv6Cidr", spec?.ipv6Cidr ?: JSONObject.NULL)
                put("instanceId", spec?.instanceId ?: activeInstanceId ?: JSONObject.NULL)
                put("isAlwaysOn", isAlwaysOnCompat())
                put("isLockdownEnabled", isLockdownCompat())
                put("lastError", connectError ?: JSONObject.NULL)
            }.toString()
        }
    }

    // ---------------------------------------------------------------------
    // IP / CIDR helpers
    // ---------------------------------------------------------------------

    private fun extractMyIpv4(info: JSONObject): Pair<String, Int>? {
        val node = info.optJSONObject("my_node_info") ?: return null
        val v4 = node.opt("virtual_ipv4") ?: return null
        if (v4 is String) {
            val trimmed = v4.trim()
            if (trimmed.isEmpty()) return null
            val parts = trimmed.split("/")
            val ip = parts[0].trim()
            val prefix = if (parts.size == 2) parts[1].toIntOrNull() ?: 24 else 24
            return ip to prefix
        }
        if (v4 is JSONObject) {
            val addrObj = v4.opt("address")
            val ip = when (addrObj) {
                is JSONObject -> {
                    val n = addrObj.optLong("addr", 0L)
                    if (n == 0L) null else intToIpv4(n)
                }
                is Number -> if (addrObj.toLong() == 0L) null else intToIpv4(addrObj.toLong())
                is String -> addrObj.trim().ifEmpty { null }
                else -> null
            } ?: return null
            val prefix = v4.optInt("network_length", 24).takeIf { it in 1..32 } ?: 24
            return ip to prefix
        }
        return null
    }

    private fun isRelayOnly(info: JSONObject): Boolean {
        val myPeerId = info.optJSONObject("my_node_info")?.optLong("peer_id", -1L) ?: -1L
        val pairs = info.optJSONArray("peer_route_pairs") ?: return false
        var hasOnline = false
        for (i in 0 until pairs.length()) {
            val pair = pairs.optJSONObject(i) ?: continue
            val route = pair.optJSONObject("route") ?: continue
            val peer = pair.optJSONObject("peer")
            val peerId = route.optLong("peer_id", -1L)
            if (myPeerId >= 0L && peerId == myPeerId) continue
            val conns = peer?.optJSONArray("conns")
            var open = false
            if (conns != null) {
                for (j in 0 until conns.length()) {
                    if (conns.optJSONObject(j)?.optBoolean("is_closed", false) != true) {
                        open = true
                        break
                    }
                }
            }
            val cost = route.optInt("cost", 99)
            val nextHop = route.optLong("next_hop_peer_id", -1L)
            val direct = cost <= 1 || nextHop == peerId
            val online = open || ((conns == null || conns.length() == 0) && !direct)
            if (!online) continue
            hasOnline = true
            if (direct) return false
        }
        return hasOnline
    }

    private fun intToIpv4(raw: Long): String =
        "${(raw ushr 24) and 0xff}.${(raw ushr 16) and 0xff}.${(raw ushr 8) and 0xff}.${raw and 0xff}"

    private fun maskedCidr(ip: String, prefix: Int): String? = normalizeCidr("$ip/$prefix")

    private fun normalizeCidr(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.contains(':')) return null
        val slash = trimmed.indexOf('/')
        val addr = (if (slash < 0) trimmed else trimmed.substring(0, slash)).trim()
        val prefix = if (slash < 0) 32 else trimmed.substring(slash + 1).trim().toIntOrNull() ?: return null
        if (prefix !in 0..32) return null
        val parts = addr.split('.')
        if (parts.size != 4) return null
        var ipInt = 0L
        for (p in parts) {
            val o = p.toIntOrNull() ?: return null
            if (o !in 0..255) return null
            ipInt = (ipInt shl 8) or o.toLong()
        }
        val mask = if (prefix == 0) 0L else (0xffffffffL shl (32 - prefix)) and 0xffffffffL
        val net = ipInt and mask
        return "${intToIpv4(net)}/$prefix"
    }

    private fun String.ipPart(): String {
        val parts = split("/")
        require(parts.size == 2 && parts[0].isNotEmpty()) { "invalid CIDR: $this" }
        return parts[0]
    }

    private fun String.prefixPart(): Int {
        val parts = split("/")
        require(parts.size == 2) { "invalid CIDR: $this" }
        val prefix = parts[1].toIntOrNull() ?: throw IllegalArgumentException("invalid CIDR prefix: $this")
        require(prefix in 0..128) { "invalid CIDR prefix: $this" }
        return prefix
    }
}
