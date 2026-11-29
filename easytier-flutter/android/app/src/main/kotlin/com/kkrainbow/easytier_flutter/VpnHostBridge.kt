package com.kkrainbow.easytier_flutter

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

/**
 * Process-wide host bridge owned by [EasyTierApplication].
 *
 * Keeping MethodChannel / EventChannel / notification watchdog / VpnEventBus
 * on the Application-scoped [FlutterEngine] means:
 *  - Closing or swiping [MainActivity] away never drops Dart's event stream or
 *    tears down the Rust core;
 *  - Notification "Disconnect" and QS-tile stop work with no Activity alive;
 *  - `VpnService.prepare()` / `POST_NOTIFICATIONS` / battery dialogs bind to
 *    whichever [MainActivity] is currently attached, without blocking headless
 *    `START_STICKY` restores when consent is already granted.
 */
internal class VpnHostBridge(context: Context) : EventChannel.StreamHandler {

    companion object {
        private const val TAG = "VpnHostBridge"

        const val METHOD_CHANNEL = "com.kkrainbow.easytier/vpn"
        const val EVENT_CHANNEL = "com.kkrainbow.easytier/vpn/events"
        const val APP_CHANNEL = "com.kkrainbow.easytier/app"

        private const val REQUEST_VPN_CONSENT = 0x5650
        private const val REQUEST_NOTIFICATIONS = 0x5651

        private const val START_TIMEOUT_MS = 10_000L
        private const val NOTIFICATION_WATCHDOG_MS = 15_000L

        private val CIDR = Regex("^[0-9a-fA-F:.]+/\\d{1,3}$")
    }

    private val appContext: Context = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())

    private var activityRef: WeakReference<Activity>? = null
    private var methodChannel: MethodChannel? = null
    private var appChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null

    private var pendingPrepareResult: MethodChannel.Result? = null
    private var pendingStartResult: MethodChannel.Result? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    private var lastConnected = false

    private val startTimeout = Runnable {
        if (pendingStartResult != null) {
            resolveStartError(
                "vpn_start_timeout",
                "The VPN service did not report a TUN fd within ${START_TIMEOUT_MS / 1000}s",
            )
            EasyTierVpnService.self?.stopTunnel(EasyTierVpnService.REASON_ERROR)
        }
    }

    private val notificationWatchdog = Runnable {
        if (!EasyTierVpnService.isForegroundAlive()) return@Runnable
        VpnNotification.notify(
            appContext,
            VpnNotification.State(connected = lastConnected, stale = true),
        )
    }

    fun attachEngine(engine: FlutterEngine) {
        if (methodChannel != null) return
        val messenger = engine.dartExecutor.binaryMessenger
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).apply {
            setMethodCallHandler(::onVpnMethodCall)
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL).apply {
            setStreamHandler(this@VpnHostBridge)
        }
        appChannel = MethodChannel(messenger, APP_CHANNEL).apply {
            setMethodCallHandler(::onAppMethodCall)
        }
    }

    fun attachActivity(activity: Activity) {
        activityRef = WeakReference(activity)
    }

    fun detachActivity(activity: Activity) {
        if (activityRef?.get() !== activity) return
        activityRef = null
        pendingPrepareResult?.let { pending ->
            pendingPrepareResult = null
            pending.error("cancelled", "activity destroyed while waiting for VPN consent", null)
        }
        pendingPermissionResult?.let { pending ->
            pendingPermissionResult = null
            pending.error("cancelled", "activity destroyed while waiting for permission", null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQUEST_VPN_CONSENT) {
            val pending = pendingPrepareResult
            pendingPrepareResult = null
            pending?.success(resultCode == Activity.RESULT_OK)
            return true
        }
        return false
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode == REQUEST_NOTIFICATIONS) {
            val pending = pendingPermissionResult
            pendingPermissionResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pending?.success(granted)
            return true
        }
        return false
    }

    // ---------------------------------------------------------------------
    // App channel (sandbox paths + battery optimization keepalive)
    // ---------------------------------------------------------------------

    private fun onAppMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "filesDir" -> result.success(appContext.filesDir.absolutePath)
            "cacheDir" -> result.success(appContext.cacheDir.absolutePath)
            "packageName" -> result.success(appContext.packageName)
            "isIgnoringBatteryOptimizations" -> result.success(isIgnoringBatteryOptimizations())
            "requestIgnoreBatteryOptimizations" -> result.success(requestIgnoreBatteryOptimizations())
            "openAppSettings" -> {
                openAppSettings()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = appContext.getSystemService(PowerManager::class.java) ?: return true
        return try {
            pm.isIgnoringBatteryOptimizations(appContext.packageName)
        } catch (_: Throwable) {
            true
        }
    }

    private fun requestIgnoreBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        if (isIgnoringBatteryOptimizations()) return true

        val direct = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
            data = Uri.parse("package:${appContext.packageName}")
        }
        if (launchSettingsIntent(direct)) return true

        val listFallback = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        if (launchSettingsIntent(listFallback)) return true

        return launchSettingsIntent(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", appContext.packageName, null)),
        )
    }

    private fun openAppSettings() {
        launchSettingsIntent(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", appContext.packageName, null)),
        )
    }

    private fun launchSettingsIntent(intent: Intent): Boolean {
        val activity = activityRef?.get()
        return try {
            if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
                activity.startActivity(intent)
            } else {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appContext.startActivity(intent)
            }
            true
        } catch (t: Throwable) {
            Log.w(TAG, "could not launch settings intent ${intent.action}", t)
            false
        }
    }

    // ---------------------------------------------------------------------
    // VPN channel
    // ---------------------------------------------------------------------

    private fun onVpnMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "prepare" -> prepareVpn(result)
            "start" -> startVpn(call, result)
            "stop" -> stopVpn(result)
            "status" -> result.success(statusPayload())
            "requestPermission" -> requestNotificationPermission(result)
            "notificationStatus" -> result.success(notificationStatusPayload())
            "openNotificationSettings" -> {
                openNotificationSettings()
                result.success(null)
            }
            "updateNotification" -> {
                updateNotification(call)
                result.success(null)
            }
            "consumeTileAction" -> result.success(EasyTierVpnTileService.consumePendingAction(appContext))
            "consumePendingRestore" -> result.success(VpnStateStore.consumePendingRestore(appContext))
            else -> result.notImplemented()
        }
    }

    private fun prepareVpn(result: MethodChannel.Result) {
        val consent = try {
            VpnService.prepare(appContext)
        } catch (t: Throwable) {
            result.error("vpn_prepare_failed", t.message, null)
            return
        }
        if (consent == null) {
            result.success(true)
            return
        }
        val activity = activityRef?.get()
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            result.error("need_foreground", "open the app to grant VPN permission", null)
            return
        }
        if (pendingPrepareResult != null) {
            result.error("vpn_busy", "another VPN consent request is already in progress", null)
            return
        }
        pendingPrepareResult = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(consent, REQUEST_VPN_CONSENT)
        } catch (t: Throwable) {
            pendingPrepareResult = null
            result.error("vpn_prepare_failed", t.message, null)
        }
    }

    private fun startVpn(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        if (args == null) {
            result.error("bad_args", "start expects a map of tunnel parameters", null)
            return
        }
        val ipv4Cidr = (args["ipv4Cidr"] as? String)?.trim().orEmpty()
        if (!CIDR.matches(ipv4Cidr)) {
            result.error("bad_args", "ipv4Cidr must be CIDR notation like 10.144.0.2/24", null)
            return
        }

        if (VpnService.prepare(appContext) != null) {
            result.error("need_prepare", "the VPN consent dialog has not been accepted", null)
            return
        }
        if (pendingStartResult != null) {
            result.error("vpn_busy", "another VPN start is already in progress", null)
            return
        }

        pendingStartResult = result
        mainHandler.postDelayed(startTimeout, START_TIMEOUT_MS)

        val intent = Intent(appContext, EasyTierVpnService::class.java).apply {
            action = EasyTierVpnService.ACTION_START
            putExtra(EasyTierVpnService.EXTRA_IPV4_CIDR, ipv4Cidr)
            putStringArrayListExtra(
                EasyTierVpnService.EXTRA_ROUTES,
                stringList(args["routes"]),
            )
            putStringArrayListExtra(
                EasyTierVpnService.EXTRA_DNS,
                stringList(args["dns"]),
            )
            putStringArrayListExtra(
                EasyTierVpnService.EXTRA_DISALLOWED_APPLICATIONS,
                stringList(args["disallowedApplications"]),
            )
            putExtra(
                EasyTierVpnService.EXTRA_MTU,
                (args["mtu"] as? Number)?.toInt() ?: EasyTierVpnService.DEFAULT_MTU,
            )
            (args["ipv6Cidr"] as? String)?.takeIf { it.contains('/') }?.let {
                putExtra(EasyTierVpnService.EXTRA_IPV6_CIDR, it)
            }
            (args["session"] as? String)?.takeIf { it.isNotBlank() }?.let {
                putExtra(EasyTierVpnService.EXTRA_SESSION, it)
            }
            (args["instanceId"] as? String)?.trim()?.takeIf { it.isNotEmpty() }?.let {
                putExtra(EasyTierVpnService.EXTRA_INSTANCE_ID, it)
            }
        }

        try {
            if (EasyTierVpnService.isForegroundAlive()) {
                // Service is already in foreground (route update or restore);
                // startService avoids Android 12+ background FGS restrictions.
                appContext.startService(intent)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                appContext.startForegroundService(intent)
            } else {
                appContext.startService(intent)
            }
        } catch (t: Throwable) {
            Log.e(TAG, "failed to start the VPN service", t)
            resolveStartError("vpn_start_failed", t.message ?: t.javaClass.simpleName)
        }
    }

    private fun stopVpn(result: MethodChannel.Result) {
        resolveStartError("cancelled", "stop requested while the VPN was starting")
        mainHandler.removeCallbacks(notificationWatchdog)
        lastConnected = false
        VpnStateStore.clearDesired(appContext)
        val service = EasyTierVpnService.self
        if (service != null) {
            service.stopTunnel(EasyTierVpnService.REASON_USER)
        } else {
            appContext.stopService(Intent(appContext, EasyTierVpnService::class.java))
        }
        result.success(null)
    }

    private fun updateNotification(call: MethodCall) {
        if (!EasyTierVpnService.isForegroundAlive()) return
        val args = call.arguments as? Map<*, *> ?: return
        val rx = (args["rxBps"] as? Number)?.toDouble() ?: 0.0
        val tx = (args["txBps"] as? Number)?.toDouble() ?: 0.0
        lastConnected = args["connected"] as? Boolean ?: (rx > 0.0 || tx > 0.0)

        VpnNotification.notify(
            appContext,
            VpnNotification.State(connected = lastConnected, rxBps = rx, txBps = tx),
        )

        mainHandler.removeCallbacks(notificationWatchdog)
        mainHandler.postDelayed(notificationWatchdog, NOTIFICATION_WATCHDOG_MS)
    }

    private fun statusPayload(): Map<String, Any?> {
        val spec = EasyTierVpnService.activeTunnel
        return mapOf(
            "running" to EasyTierVpnService.isRunning(),
            "ipv4Cidr" to spec?.ipv4Cidr,
            "ipv6Cidr" to spec?.ipv6Cidr,
            "routes" to (spec?.routes ?: emptyList<String>()),
            "dns" to (spec?.dns ?: emptyList<String>()),
            "mtu" to (spec?.mtu ?: 0),
            "instanceId" to spec?.instanceId,
            "lastError" to EasyTierVpnService.lastStartError,
        )
    }

    private fun notificationStatusPayload(): Map<String, Any?> {
        val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            appContext.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        val enabled = appContext.getSystemService(NotificationManager::class.java)
            ?.areNotificationsEnabled() ?: false
        return mapOf("granted" to granted, "enabled" to enabled)
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (appContext.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        val activity = activityRef?.get()
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            result.success(false)
            return
        }
        if (pendingPermissionResult != null) {
            result.error("vpn_busy", "another permission request is already in progress", null)
            return
        }
        pendingPermissionResult = result
        activity.requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_NOTIFICATIONS,
        )
    }

    private fun openNotificationSettings() {
        val primary = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, appContext.packageName)
        if (launchSettingsIntent(primary)) return
        openAppSettings()
    }

    private fun stringList(raw: Any?): ArrayList<String> {
        val list = raw as? List<*> ?: return ArrayList()
        return list.mapNotNull { it as? String }.toCollection(ArrayList())
    }

    // ---------------------------------------------------------------------
    // EventChannel + service event fan-in
    // ---------------------------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        VpnEventBus.register(vpnEventListener)
        VpnTileBridge.listener = tileActionListener
    }

    override fun onCancel(arguments: Any?) {
        VpnTileBridge.listener = null
        VpnEventBus.register(null)
        eventSink = null
    }

    private val vpnEventListener = VpnEventBus.Listener { event ->
        when (event["type"]) {
            "started" -> {
                val pending = pendingStartResult
                if (pending != null) {
                    mainHandler.removeCallbacks(startTimeout)
                    pendingStartResult = null
                    pending.success(event)
                } else {
                    eventSink?.success(event)
                }
            }
            "error" -> {
                val message = event["message"] as? String
                if (pendingStartResult != null) {
                    resolveStartError("vpn_start_failed", message)
                } else {
                    eventSink?.success(event)
                }
            }
            "stopped" -> {
                lastConnected = false
                mainHandler.removeCallbacks(notificationWatchdog)
                eventSink?.success(event)
            }
            else -> eventSink?.success(event)
        }
    }

    private val tileActionListener: (String) -> Boolean = { action ->
        val sink = eventSink
        if (sink == null) {
            false
        } else {
            sink.success(mapOf("type" to "tileAction", "action" to action))
            true
        }
    }

    private fun resolveStartError(code: String, message: String?) {
        mainHandler.removeCallbacks(startTimeout)
        val pending = pendingStartResult ?: return
        pendingStartResult = null
        pending.error(code, message, null)
    }
}
