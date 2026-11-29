package com.kkrainbow.easytier_flutter

import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.util.Log

/**
 * One established Android TUN, described by the request that created it.
 *
 * Android has no way to read this back from the interface, so the service is
 * the source of truth for "what is currently established" and [VpnHostBridge]
 * serves it to Dart through the `status` method (and the `start` result).
 */
data class VpnTunnelSpec(
    val ipv4Cidr: String,
    val routes: List<String>,
    val dns: List<String>,
    val mtu: Int,
    val ipv6Cidr: String?,
    val session: String,
    val instanceId: String? = null,
    val disallowedApplications: List<String> = emptyList(),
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
                disallowedApplications =
                    intent.getStringArrayListExtra(EasyTierVpnService.EXTRA_DISALLOWED_APPLICATIONS)
                        ?.filterNotNull().orEmpty(),
            )
        }
    }
}

/**
 * EasyTier's Android data plane: a real [VpnService] that owns the process-wide
 * TUN slot.
 *
 * Lifecycle design (aligned with WireGuard / Tailscale / sing-box / CMFA):
 *  - Lives independently of [MainActivity]: swiping the task from Recents
 *    (`onTaskRemoved`) does NOT stop the tunnel;
 *  - Persists the desired tunnel spec in [VpnStateStore] when active and clears
 *    it on explicit stop / `onRevoke` / fatal error, so an OS `START_STICKY`
 *    restart or Always-on VPN (`android.net.VpnService`) can ask the
 *    Application-owned FlutterEngine to restore the core without creating a
 *    ghost VPN icon;
 *  - Observes default underlying network transitions via [ConnectivityManager]
 *    and notifies Dart so peers/routes reconcile promptly across Wi-Fi ↔ cellular.
 */
class EasyTierVpnService : VpnService() {

    companion object {
        private const val TAG = "EasyTierVpnService"

        const val ACTION_START = "com.kkrainbow.easytier_flutter.action.VPN_START"
        const val ACTION_DISCONNECT = VpnNotification.ACTION_DISCONNECT

        const val EXTRA_IPV4_CIDR = "com.kkrainbow.easytier_flutter.extra.IPV4_CIDR"
        const val EXTRA_IPV6_CIDR = "com.kkrainbow.easytier_flutter.extra.IPV6_CIDR"
        const val EXTRA_ROUTES = "com.kkrainbow.easytier_flutter.extra.ROUTES"
        const val EXTRA_DNS = "com.kkrainbow.easytier_flutter.extra.DNS"
        const val EXTRA_MTU = "com.kkrainbow.easytier_flutter.extra.MTU"
        const val EXTRA_SESSION = "com.kkrainbow.easytier_flutter.extra.SESSION"
        const val EXTRA_INSTANCE_ID = "com.kkrainbow.easytier_flutter.extra.INSTANCE_ID"
        const val EXTRA_DISALLOWED_APPLICATIONS =
            "com.kkrainbow.easytier_flutter.extra.DISALLOWED_APPLICATIONS"

        const val DEFAULT_SESSION = "EasyTier"
        const val DEFAULT_MTU = 1300

        private const val RESTORE_TIMEOUT_MS = 30_000L
        private const val NETWORK_EVENT_DEBOUNCE_MS = 500L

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

        /** True when a TUN interface is currently established and open. */
        fun isRunning(): Boolean {
            val service = self ?: return false
            return service.established && activeTunnel != null && !service.tearingDown
        }

        /** True while the foreground service itself is active (including restoring). */
        fun isForegroundAlive(): Boolean {
            val service = self ?: return false
            return !service.tearingDown
        }
    }

    private var tunFd: Int = -1
    private var established = false
    private var restoring = false
    private var tearingDown = false

    private val mainHandler = Handler(Looper.getMainLooper())
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastDefaultNetworkHandle: Long? = null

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
            Log.i(TAG, "underlying network changed; notifying Dart")
            VpnEventBus.emit(mapOf("type" to "networkChanged"))
        }
    }

    override fun onCreate() {
        super.onCreate()
        self = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        tearingDown = false

        // Notification "Disconnect": drop the tunnel without opening the app.
        if (intent?.action == ACTION_DISCONNECT) {
            VpnStateStore.clearDesired(this)
            stopTunnel(REASON_USER)
            return START_NOT_STICKY
        }

        // System restart (START_STICKY with null intent) or Always-on VPN.
        if (intent == null || intent.action == SERVICE_INTERFACE) {
            return handleSystemRestartOrAlwaysOn()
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

        // Single TUN only: replace any previous interface in-place without
        // tearing down the foreground service first.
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

        Log.i(TAG, "tunnel established, fd=$tunFd ipv4=${spec.ipv4Cidr} routes=${spec.routes}")
        VpnNotification.notify(this, VpnNotification.State(connected = false))
        VpnEventBus.emit(startedPayload(spec, tunFd))
        EasyTierVpnTileService.requestStateUpdate(this)

        return START_STICKY
    }

    private fun handleSystemRestartOrAlwaysOn(): Int {
        // Android 8+ requires startForeground() shortly after an FGS restart /
        // Always-on invocation even if we immediately decide to stop.
        try {
            startInForeground(VpnNotification.State(connected = false, reconnecting = true))
        } catch (t: Throwable) {
            Log.w(TAG, "could not enter foreground during restart", t)
            stopSelf()
            return START_NOT_STICKY
        }

        val saved = VpnStateStore.loadDesiredSpec(this)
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
        // Mature VPNs keep running when the user swipes the UI card away.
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
        lastDefaultNetworkHandle = cm.activeNetwork?.networkHandle
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val handle = network.networkHandle
                val previous = lastDefaultNetworkHandle
                lastDefaultNetworkHandle = handle
                if (previous != null && previous != handle) {
                    mainHandler.removeCallbacks(emitNetworkChanged)
                    mainHandler.postDelayed(emitNetworkChanged, NETWORK_EVENT_DEBOUNCE_MS)
                }
            }

            override fun onLost(network: Network) {
                if (lastDefaultNetworkHandle == network.networkHandle) {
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

    private fun unregisterNetworkMonitor() {
        val callback = networkCallback ?: return
        networkCallback = null
        lastDefaultNetworkHandle = null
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
        for (server in spec.dns) {
            builder.addDnsServer(server)
        }

        try {
            builder.addDisallowedApplication(packageName)
        } catch (t: Throwable) {
            Log.w(TAG, "could not exclude $packageName from the tunnel", t)
        }
        for (app in spec.disallowedApplications) {
            if (app == packageName) continue
            try {
                builder.addDisallowedApplication(app)
            } catch (t: Throwable) {
                Log.w(TAG, "could not exclude $app from the tunnel", t)
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        return builder.establish()
            ?: throw IllegalStateException("VpnService.establish() returned null")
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
