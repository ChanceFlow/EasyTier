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
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.util.Log
import java.net.InetAddress

/**
 * One established Android TUN, described by the request that created it.
 */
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
) {
    companion object {
        fun fromIntent(intent: Intent?): VpnTunnelSpec? {
            if (intent == null) return null
            val ipv4 = intent.getStringExtra(EasyTierVpnService.EXTRA_IPV4_CIDR)?.trim()
            if (ipv4.isNullOrEmpty()) return null
            return VpnTunnelSpec(
                ipv4Cidr = ipv4,
                routes = intent.getStringArrayListExtra(EasyTierVpnService.EXTRA_ROUTES)
                    ?.filterNotNull().orEmpty(),
                dns = intent.getStringArrayListExtra(EasyTierVpnService.EXTRA_DNS)
                    ?.filterNotNull().orEmpty(),
                mtu = intent.getIntExtra(
                    EasyTierVpnService.EXTRA_MTU,
                    EasyTierVpnService.DEFAULT_MTU,
                ).takeIf { it > 0 } ?: EasyTierVpnService.DEFAULT_MTU,
                ipv6Cidr = intent.getStringExtra(EasyTierVpnService.EXTRA_IPV6_CIDR)
                    ?.takeIf { it.contains('/') },
                session = intent.getStringExtra(EasyTierVpnService.EXTRA_SESSION)
                    ?.takeIf { it.isNotBlank() } ?: EasyTierVpnService.DEFAULT_SESSION,
                instanceId = intent.getStringExtra(EasyTierVpnService.EXTRA_INSTANCE_ID)
                    ?.trim()?.takeIf { it.isNotEmpty() },
                bypassLan = intent.getBooleanExtra(EasyTierVpnService.EXTRA_BYPASS_LAN, true),
                splitMode = intent.getStringExtra(EasyTierVpnService.EXTRA_SPLIT_MODE)
                    ?.trim()?.takeIf { it.isNotEmpty() } ?: "all",
                disallowedApplications =
                    intent.getStringArrayListExtra(EasyTierVpnService.EXTRA_DISALLOWED_APPLICATIONS)
                        ?.filterNotNull().orEmpty(),
                allowedApplications =
                    intent.getStringArrayListExtra(EasyTierVpnService.EXTRA_ALLOWED_APPLICATIONS)
                        ?.filterNotNull().orEmpty(),
            )
        }
    }
}

/**
 * EasyTier's Android data plane: a real [VpnService] that owns the process-wide
 * TUN slot.
 */
class EasyTierVpnService : VpnService() {

    companion object {
        private const val TAG = "EasyTierVpnService"

        const val ACTION_START = "com.kkrainbow.easytier_flutter.action.VPN_START"
        const val ACTION_BOOT_RESTORE = "com.kkrainbow.easytier_flutter.action.VPN_BOOT_RESTORE"
        const val ACTION_DISCONNECT = VpnNotification.ACTION_DISCONNECT

        const val EXTRA_IPV4_CIDR = "com.kkrainbow.easytier_flutter.extra.IPV4_CIDR"
        const val EXTRA_IPV6_CIDR = "com.kkrainbow.easytier_flutter.extra.IPV6_CIDR"
        const val EXTRA_ROUTES = "com.kkrainbow.easytier_flutter.extra.ROUTES"
        const val EXTRA_DNS = "com.kkrainbow.easytier_flutter.extra.DNS"
        const val EXTRA_MTU = "com.kkrainbow.easytier_flutter.extra.MTU"
        const val EXTRA_SESSION = "com.kkrainbow.easytier_flutter.extra.SESSION"
        const val EXTRA_INSTANCE_ID = "com.kkrainbow.easytier_flutter.extra.INSTANCE_ID"
        const val EXTRA_BYPASS_LAN = "com.kkrainbow.easytier_flutter.extra.BYPASS_LAN"
        const val EXTRA_SPLIT_MODE = "com.kkrainbow.easytier_flutter.extra.SPLIT_MODE"
        const val EXTRA_DISALLOWED_APPLICATIONS =
            "com.kkrainbow.easytier_flutter.extra.DISALLOWED_APPLICATIONS"
        const val EXTRA_ALLOWED_APPLICATIONS =
            "com.kkrainbow.easytier_flutter.extra.ALLOWED_APPLICATIONS"

        const val DEFAULT_SESSION = "EasyTier"
        const val DEFAULT_MTU = 1300

        private const val RESTORE_TIMEOUT_MS = 30_000L
        private const val NETWORK_EVENT_DEBOUNCE_MS = 500L

        private val LAN_BYPASS_CIDRS = listOf(
            "10.0.0.0/8",
            "172.16.0.0/12",
            "192.168.0.0/16",
            "169.254.0.0/16",
            "224.0.0.0/4",
        )

        const val REASON_USER = "user"
        const val REASON_REVOKED = "revoked"
        const val REASON_DESTROY = "destroy"
        const val REASON_SUPERSEDED = "superseded"
        const val REASON_ERROR = "error"

        @Volatile
        var self: EasyTierVpnService? = null

        @Volatile
        var activeTunnel: VpnTunnelSpec? = null

        @Volatile
        var lastStartError: String? = null

        fun isRunning(): Boolean {
            val service = self ?: return false
            return service.established && activeTunnel != null && !service.tearingDown
        }

        fun isForegroundAlive(): Boolean {
            val service = self ?: return false
            return !service.tearingDown
        }

        fun isAlwaysOnActive(): Boolean {
            val service = self ?: return false
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                try {
                    service.isAlwaysOn
                } catch (_: Throwable) {
                    false
                }
            } else {
                false
            }
        }

        fun isLockdownActive(): Boolean {
            val service = self ?: return false
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                try {
                    service.isLockdownEnabled
                } catch (_: Throwable) {
                    false
                }
            } else {
                false
            }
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

    private var tunFd: Int = -1
    private var established = false
    private var restoring = false
    private var tearingDown = false

    private val mainHandler = Handler(Looper.getMainLooper())
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastDefaultNetworkHandle: Long? = null
    private var lastTransport: String = "none"

    private val restoreTimeout = Runnable {
        if (restoring && !established) {
            Log.w(TAG, "restore timed out after ${RESTORE_TIMEOUT_MS / 1000}s; stopping service")
            VpnStateStore.clearDesired(this)
            lastStartError = "Timed out restoring the VPN tunnel"
            stopTunnel(REASON_ERROR)
        }
    }

    private val emitNetworkChanged = Runnable {
        if (established && !tearingDown) {
            Log.i(TAG, "underlying network changed (transport=$lastTransport); notifying Dart")
            VpnEventBus.emit(
                mapOf(
                    "type" to "networkChanged",
                    "transport" to lastTransport,
                ),
            )
        }
    }

    override fun onCreate() {
        super.onCreate()
        self = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        tearingDown = false

        if (intent?.action == ACTION_DISCONNECT) {
            VpnStateStore.clearDesired(this)
            stopTunnel(REASON_USER)
            return START_NOT_STICKY
        }

        if (intent?.action == ACTION_BOOT_RESTORE) {
            return handleSystemRestartOrAlwaysOn(allowAutoBoot = true)
        }

        if (intent == null || intent.action == SERVICE_INTERFACE) {
            return handleSystemRestartOrAlwaysOn(allowAutoBoot = false)
        }

        val spec = VpnTunnelSpec.fromIntent(intent)
        if (spec == null) {
            Log.e(TAG, "start requested without a tunnel request; refusing")
            lastStartError = "start requested without a tunnel request"
            try {
                startInForeground(VpnNotification.State(connected = false))
            } catch (_: Throwable) {
            }
            VpnStateStore.clearDesired(this)
            VpnEventBus.emit(errorPayload(lastStartError))
            stopTunnel(REASON_ERROR)
            return START_NOT_STICKY
        }

        restoring = false
        mainHandler.removeCallbacks(restoreTimeout)

        if (established || tunFd >= 0) {
            releaseTunnel(REASON_SUPERSEDED)
        }

        try {
            startInForeground(VpnNotification.State(connected = false))
        } catch (t: Throwable) {
            lastStartError = t.message ?: t.javaClass.simpleName
            Log.e(TAG, "failed to enter the foreground", t)
            VpnStateStore.clearDesired(this)
            VpnEventBus.emit(errorPayload(lastStartError))
            stopTunnel(REASON_ERROR)
            return START_NOT_STICKY
        }

        val pfd = try {
            establish(spec)
        } catch (t: Throwable) {
            lastStartError = t.message ?: t.javaClass.simpleName
            Log.e(TAG, "failed to establish the TUN", t)
            VpnStateStore.clearDesired(this)
            VpnEventBus.emit(errorPayload(lastStartError))
            stopTunnel(REASON_ERROR)
            return START_NOT_STICKY
        }

        tunFd = pfd.detachFd()
        established = true
        activeTunnel = spec
        lastStartError = null
        VpnStateStore.saveDesired(this, spec)
        registerNetworkMonitor()

        Log.i(
            TAG,
            "tunnel established, fd=$tunFd ipv4=${spec.ipv4Cidr} " +
                "routes=${spec.routes} split=${spec.splitMode} bypassLan=${spec.bypassLan}",
        )
        VpnNotification.notify(this, VpnNotification.State(connected = false))
        VpnEventBus.emit(startedPayload(spec, tunFd))
        EasyTierVpnTileService.requestStateUpdate(this)

        return START_STICKY
    }

    private fun handleSystemRestartOrAlwaysOn(allowAutoBoot: Boolean): Int {
        try {
            startInForeground(VpnNotification.State(connected = false, reconnecting = true))
        } catch (t: Throwable) {
            Log.w(TAG, "could not enter foreground during restart", t)
            stopSelf()
            return START_NOT_STICKY
        }

        val saved = if (allowAutoBoot) {
            VpnStateStore.loadAutoBootSpec(this)
        } else {
            VpnStateStore.loadDesiredSpec(this)
        }
        if (saved == null || prepare(this) != null) {
            Log.i(TAG, "no desired tunnel to restore (saved=${saved != null}); stopping")
            VpnStateStore.clearDesired(this)
            stopForeground(STOP_FOREGROUND_REMOVE)
            if (self === this) self = null
            stopSelf()
            return START_NOT_STICKY
        }

        if (established && activeTunnel != null) {
            return START_STICKY
        }

        restoring = true
        mainHandler.removeCallbacks(restoreTimeout)
        mainHandler.postDelayed(restoreTimeout, RESTORE_TIMEOUT_MS)
        VpnStateStore.savePendingRestore(this, saved.instanceId)
        Log.i(TAG, "requesting core restore for instance=${saved.instanceId ?: "default"}")
        VpnEventBus.emit(
            mapOf(
                "type" to "restore",
                "instanceId" to saved.instanceId,
                "ipv4Cidr" to saved.ipv4Cidr,
            ),
        )
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        Log.i(TAG, "task removed from recents; keeping VPN foreground service alive")
    }

    override fun onDestroy() {
        Log.d(TAG, "service destroying")
        mainHandler.removeCallbacks(restoreTimeout)
        mainHandler.removeCallbacks(emitNetworkChanged)
        restoring = false
        releaseTunnel(REASON_DESTROY)
        if (self === this) self = null
        EasyTierVpnTileService.requestStateUpdate(this)
        super.onDestroy()
    }

    override fun onRevoke() {
        Log.i(TAG, "vpn slot revoked by the system")
        mainHandler.removeCallbacks(restoreTimeout)
        restoring = false
        VpnStateStore.clearDesired(this)
        releaseTunnel(REASON_REVOKED)
        stopForeground(STOP_FOREGROUND_REMOVE)
        if (self === this) self = null
        EasyTierVpnTileService.requestStateUpdate(this)
        super.onRevoke()
        stopSelf()
    }

    fun stopTunnel(reason: String) {
        if (tearingDown) return
        tearingDown = true
        restoring = false
        mainHandler.removeCallbacks(restoreTimeout)
        mainHandler.removeCallbacks(emitNetworkChanged)
        if (reason != REASON_SUPERSEDED) {
            VpnStateStore.clearDesired(this)
        }
        releaseTunnel(reason)
        stopForeground(STOP_FOREGROUND_REMOVE)
        if (self === this) self = null
        EasyTierVpnTileService.requestStateUpdate(this)
        stopSelf()
    }

    private fun releaseTunnel(reason: String) {
        unregisterNetworkMonitor()
        val wasEstablished = established || tunFd >= 0
        established = false
        val fd = tunFd
        tunFd = -1
        activeTunnel = null
        if (fd >= 0) {
            try {
                ParcelFileDescriptor.adoptFd(fd).close()
            } catch (t: Throwable) {
                Log.w(TAG, "failed to close TUN fd $fd", t)
            }
        }
        if (wasEstablished) {
            Log.i(TAG, "tunnel released, reason=$reason")
            VpnEventBus.emit(mapOf("type" to "stopped", "reason" to reason))
            EasyTierVpnTileService.requestStateUpdate(this)
        }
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
                    mainHandler.removeCallbacks(emitNetworkChanged)
                    mainHandler.postDelayed(emitNetworkChanged, NETWORK_EVENT_DEBOUNCE_MS)
                }
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val nextTransport = transportOf(cm, network)
                if (nextTransport != lastTransport) {
                    lastTransport = nextTransport
                    updateUnderlyingNetwork(network)
                    mainHandler.removeCallbacks(emitNetworkChanged)
                    mainHandler.postDelayed(emitNetworkChanged, NETWORK_EVENT_DEBOUNCE_MS)
                }
            }

            override fun onLost(network: Network) {
                if (lastDefaultNetworkHandle == network.networkHandle) {
                    val current = cm.activeNetwork
                    lastDefaultNetworkHandle = current?.networkHandle
                    lastTransport = transportOf(cm, current)
                    updateUnderlyingNetwork(current)
                    mainHandler.removeCallbacks(emitNetworkChanged)
                    mainHandler.postDelayed(emitNetworkChanged, NETWORK_EVENT_DEBOUNCE_MS)
                }
            }
        }
        try {
            cm.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (t: Throwable) {
            Log.w(TAG, "could not register default network callback", t)
        }
    }

    private fun updateUnderlyingNetwork(network: Network?) {
        if (!established) return
        try {
            setUnderlyingNetworks(network?.let { arrayOf(it) })
        } catch (t: Throwable) {
            Log.w(TAG, "setUnderlyingNetworks failed", t)
        }
    }

    private fun unregisterNetworkMonitor() {
        val callback = networkCallback ?: return
        networkCallback = null
        lastDefaultNetworkHandle = null
        lastTransport = "none"
        try {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback)
        } catch (_: Throwable) {
        }
    }

    private fun startInForeground(state: VpnNotification.State) {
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
    }

    private fun establish(spec: VpnTunnelSpec): ParcelFileDescriptor {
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

        // When routing all traffic through an exit node (0.0.0.0/0), optionally
        // exclude RFC1918/link-local LAN subnets on Android 13+ so printers,
        // routers, and NAS stay reachable. Specific longer mesh/proxy routes
        // added above still win via longest-prefix match unless identical.
        if (spec.bypassLan &&
            spec.routes.any { it.trim() == "0.0.0.0/0" } &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
        ) {
            val nonDefaultRoutes = spec.routes.filter { it.trim() != "0.0.0.0/0" }
            for (lan in LAN_BYPASS_CIDRS) {
                if (nonDefaultRoutes.any { it.trim() == lan }) continue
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
            // Allowlist mode: only selected apps enter the tunnel; leaving
            // `packageName` out keeps the EasyTier core sockets outside the TUN.
            var addedAny = false
            for (app in spec.allowedApplications) {
                if (app == packageName) continue
                try {
                    builder.addAllowedApplication(app)
                    addedAny = true
                } catch (t: Throwable) {
                    Log.w(TAG, "could not include $app in tunnel", t)
                }
            }
            if (!addedAny) {
                excludeSelf(builder)
            }
        } else {
            excludeSelf(builder)
            if (spec.splitMode == "exclude") {
                for (app in spec.disallowedApplications) {
                    if (app == packageName) continue
                    try {
                        builder.addDisallowedApplication(app)
                    } catch (t: Throwable) {
                        Log.w(TAG, "could not exclude $app from tunnel", t)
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
        } catch (t: Throwable) {
            Log.w(TAG, "could not exclude $packageName from the tunnel", t)
        }
    }

    private fun String.ipPart(): String {
        val parts = split("/")
        require(parts.size == 2 && parts[0].isNotEmpty()) { "invalid CIDR: $this" }
        return parts[0]
    }

    private fun String.prefixPart(): Int {
        val parts = split("/")
        require(parts.size == 2) { "invalid CIDR: $this" }
        val prefix = parts[1].toIntOrNull()
            ?: throw IllegalArgumentException("invalid CIDR prefix: $this")
        require(prefix in 0..128) { "invalid CIDR prefix: $this" }
        return prefix
    }

    private fun startedPayload(spec: VpnTunnelSpec, fd: Int): Map<String, Any?> = mapOf(
        "type" to "started",
        "fd" to fd,
        "ipv4Cidr" to spec.ipv4Cidr,
        "ipv6Cidr" to spec.ipv6Cidr,
        "routes" to spec.routes,
        "dns" to spec.dns,
        "mtu" to spec.mtu,
        "session" to spec.session,
        "instanceId" to spec.instanceId,
    )

    private fun errorPayload(message: String?): Map<String, Any?> = mapOf(
        "type" to "error",
        "message" to (message ?: "unknown VPN error"),
    )
}
