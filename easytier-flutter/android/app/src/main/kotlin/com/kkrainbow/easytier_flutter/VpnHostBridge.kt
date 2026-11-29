package com.kkrainbow.easytier_flutter

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.concurrent.Executors

/**
 * UI-process bridge hosted by [MainActivity].
 *
 * Binds to [EasyTierVpnService] running in `android:process=":vpn"` over
 * [IEasyTierVpnService] AIDL and forwards:
 *  - `com.kkrainbow.easytier/vpn_service` (core + tunnel orchestration)
 *  - `com.kkrainbow.easytier/vpn`         (VPN consent + notification status)
 *  - `com.kkrainbow.easytier/vpn/events`  (pushed core/state/network events)
 *  - `com.kkrainbow.easytier/app`         (sandbox paths, battery, apps, SAF)
 */
internal class VpnHostBridge(context: Context) : EventChannel.StreamHandler {

    companion object {
        private const val TAG = "VpnHostBridge"

        const val SERVICE_CHANNEL = "com.kkrainbow.easytier/vpn_service"
        const val METHOD_CHANNEL = "com.kkrainbow.easytier/vpn"
        const val EVENT_CHANNEL = "com.kkrainbow.easytier/vpn/events"
        const val APP_CHANNEL = "com.kkrainbow.easytier/app"

        private const val REQUEST_VPN_CONSENT = 0x5650
        private const val REQUEST_NOTIFICATIONS = 0x5651
        private const val REQUEST_PICK_CONFIG = 0x5652
        private const val REQUEST_SAVE_CONFIG = 0x5653

        private const val BIND_TIMEOUT_MS = 6_000L
        private const val NETWORK_DEBOUNCE_MS = 400L
        private const val MAX_CONFIG_BYTES = 1024 * 1024 // 1 MiB
    }

    private val appContext: Context = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    private var activityRef: WeakReference<Activity>? = null
    private var serviceChannel: MethodChannel? = null
    private var methodChannel: MethodChannel? = null
    private var appChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null

    private var pendingPrepareResult: MethodChannel.Result? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingPickFileResult: MethodChannel.Result? = null
    private var pendingSaveFileResult: MethodChannel.Result? = null
    private var pendingSaveContent: String? = null
    private var pendingImportPayload: Map<String, String>? = null

    @Volatile
    private var remoteService: IEasyTierVpnService? = null
    private var bound = false
    private val pendingBindWaiters = ArrayList<Pair<(IEasyTierVpnService) -> Unit, (String) -> Unit>>()

    private var appNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastAppTransport: String = "none"

    private val remoteCallback = object : IEasyTierVpnCallback.Stub() {
        override fun onCoreEvent(eventJson: String?) {
            if (eventJson.isNullOrBlank()) return
            mainHandler.post {
                eventSink?.success(
                    mapOf("type" to "coreEvent", "json" to eventJson),
                )
            }
        }

        override fun onStateChanged(snapshotJson: String?) {
            if (snapshotJson.isNullOrBlank()) return
            mainHandler.post {
                eventSink?.success(
                    mapOf("type" to "stateSnapshot", "json" to snapshotJson),
                )
            }
        }
    }

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val stub = IEasyTierVpnService.Stub.asInterface(service)
            remoteService = stub
            try {
                stub?.registerCallback(remoteCallback)
            } catch (t: Throwable) {
                Log.w(TAG, "registerCallback failed", t)
            }
            if (stub != null) {
                drainBindWaitersSuccess(stub)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            remoteService = null
        }
    }

    private val emitAppNetworkChange = Runnable {
        eventSink?.success(
            mapOf(
                "type" to "networkChanged",
                "transport" to lastAppTransport,
            ),
        )
    }

    fun attachEngine(engine: FlutterEngine, activity: Activity) {
        activityRef = WeakReference(activity)
        if (methodChannel != null) return
        val messenger = engine.dartExecutor.binaryMessenger
        serviceChannel = MethodChannel(messenger, SERVICE_CHANNEL).apply {
            setMethodCallHandler(::onVpnServiceMethodCall)
        }
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).apply {
            setMethodCallHandler(::onVpnMethodCall)
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL).apply {
            setStreamHandler(this@VpnHostBridge)
        }
        appChannel = MethodChannel(messenger, APP_CHANNEL).apply {
            setMethodCallHandler(::onAppMethodCall)
        }
        ensureBound()
        registerAppNetworkMonitor()
    }

    fun attachActivity(activity: Activity) {
        activityRef = WeakReference(activity)
        ensureBound()
    }

    fun detach() {
        unregisterAppNetworkMonitor()
        val svc = remoteService
        if (svc != null) {
            try {
                svc.unregisterCallback(remoteCallback)
            } catch (_: Throwable) {
            }
        }
        remoteService = null
        if (bound) {
            bound = false
            try {
                appContext.unbindService(serviceConnection)
            } catch (_: Throwable) {
            }
        }
        drainBindWaitersError("Activity detached before :vpn service bound")
        activityRef = null
        serviceChannel?.setMethodCallHandler(null)
        methodChannel?.setMethodCallHandler(null)
        appChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        serviceChannel = null
        methodChannel = null
        appChannel = null
        eventChannel = null
        eventSink = null
    }

    private fun ensureBound() {
        if (bound && remoteService != null) return
        if (!bound) {
            val intent = Intent(appContext, EasyTierVpnService::class.java)
            try {
                bound = appContext.bindService(
                    intent,
                    serviceConnection,
                    Context.BIND_AUTO_CREATE,
                )
            } catch (t: Throwable) {
                Log.e(TAG, "bindService(:vpn) failed", t)
            }
        }
    }

    private fun withService(
        result: MethodChannel.Result,
        block: (IEasyTierVpnService) -> Unit,
    ) {
        val current = remoteService
        if (current != null) {
            ioExecutor.execute {
                try {
                    block(current)
                } catch (t: Throwable) {
                    mainHandler.post {
                        result.error("vpn_ipc_error", t.message ?: t.javaClass.simpleName, null)
                    }
                }
            }
            return
        }

        ensureBound()
        val entry: Pair<(IEasyTierVpnService) -> Unit, (String) -> Unit> = Pair(
            { svc ->
                ioExecutor.execute {
                    try {
                        block(svc)
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("vpn_ipc_error", t.message ?: t.javaClass.simpleName, null)
                        }
                    }
                }
            },
            { msg ->
                mainHandler.post {
                    result.error("vpn_service_unavailable", msg, null)
                }
            },
        )
        synchronized(pendingBindWaiters) {
            pendingBindWaiters.add(entry)
        }
        mainHandler.postDelayed({
            val removed: Boolean
            synchronized(pendingBindWaiters) {
                removed = pendingBindWaiters.remove(entry)
            }
            if (removed) {
                entry.second("Timed out binding to :vpn service")
            }
        }, BIND_TIMEOUT_MS)
    }

    private fun drainBindWaitersSuccess(svc: IEasyTierVpnService) {
        val copy: List<Pair<(IEasyTierVpnService) -> Unit, (String) -> Unit>>
        synchronized(pendingBindWaiters) {
            copy = pendingBindWaiters.toList()
            pendingBindWaiters.clear()
        }
        for (waiter in copy) {
            waiter.first(svc)
        }
    }

    private fun drainBindWaitersError(message: String) {
        val copy: List<Pair<(IEasyTierVpnService) -> Unit, (String) -> Unit>>
        synchronized(pendingBindWaiters) {
            copy = pendingBindWaiters.toList()
            pendingBindWaiters.clear()
        }
        for (waiter in copy) {
            waiter.second(message)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQUEST_VPN_CONSENT -> {
                val pending = pendingPrepareResult
                pendingPrepareResult = null
                pending?.success(resultCode == Activity.RESULT_OK)
                return true
            }
            REQUEST_PICK_CONFIG -> {
                val pending = pendingPickFileResult
                pendingPickFileResult = null
                if (pending == null) return true
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null) {
                    pending.success(null)
                } else {
                    readPickedUri(uri, pending)
                }
                return true
            }
            REQUEST_SAVE_CONFIG -> {
                val pending = pendingSaveFileResult
                val content = pendingSaveContent
                pendingSaveFileResult = null
                pendingSaveContent = null
                if (pending == null) return true
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null || content == null) {
                    pending.success(false)
                } else {
                    writeUri(uri, content, pending)
                }
                return true
            }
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
    // `:vpn` AIDL bridge channel (`com.kkrainbow.easytier/vpn_service`)
    // ---------------------------------------------------------------------

    private fun onVpnServiceMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "init" -> withService(result) { svc ->
                val info = svc.configStoreInfoJson
                mainHandler.post { result.success(info) }
            }
            "getCoreVersion" -> withService(result) { svc ->
                val v = svc.coreVersion
                mainHandler.post { result.success(v) }
            }
            "listInstances" -> withService(result) { svc ->
                val list = svc.listInstancesJson()
                mainHandler.post { result.success(list) }
            }
            "saveConfig" -> {
                val args = call.arguments as? Map<*, *>
                val instanceId = args?.get("instanceId") as? String
                val configJson = args?.get("configJson") as? String
                val toml = args?.get("toml") as? String
                if (configJson == null) {
                    result.error("bad_args", "configJson required", null)
                    return
                }
                withService(result) { svc ->
                    val saved = svc.saveConfigJson(instanceId, configJson, toml)
                    mainHandler.post { result.success(saved) }
                }
            }
            "deleteInstance" -> {
                val id = call.arguments as? String
                if (id == null) {
                    result.error("bad_args", "id required", null)
                    return
                }
                withService(result) { svc ->
                    svc.deleteInstance(id)
                    mainHandler.post { result.success(null) }
                }
            }
            "validateToml" -> {
                val toml = call.arguments as? String
                if (toml == null) {
                    result.error("bad_args", "toml required", null)
                    return
                }
                withService(result) { svc ->
                    val err = svc.validateToml(toml)
                    mainHandler.post { result.success(err) }
                }
            }
            "parseConfigToJson" -> {
                val toml = call.arguments as? String
                if (toml == null) {
                    result.error("bad_args", "toml required", null)
                    return
                }
                withService(result) { svc ->
                    val json = svc.parseConfigToJson(toml)
                    mainHandler.post { result.success(json) }
                }
            }
            "connectInstance" -> {
                val args = call.arguments as? Map<*, *>
                val instanceId = args?.get("instanceId") as? String
                val vpnOptionsJson = args?.get("vpnOptionsJson") as? String ?: "{}"
                if (instanceId == null) {
                    result.error("bad_args", "instanceId required", null)
                    return
                }
                // Promote :vpn from UI process directly so Android grants
                // foreground-start privilege immediately, then bind-call too.
                val startIntent = Intent(appContext, EasyTierVpnService::class.java).apply {
                    action = EasyTierVpnService.ACTION_START
                    putExtra(EasyTierVpnService.EXTRA_INSTANCE_ID, instanceId)
                    putExtra(EasyTierVpnService.EXTRA_VPN_OPTIONS_JSON, vpnOptionsJson)
                }
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        appContext.startForegroundService(startIntent)
                    } else {
                        appContext.startService(startIntent)
                    }
                    result.success(null)
                } catch (t: Throwable) {
                    withService(result) { svc ->
                        svc.connectInstance(instanceId, vpnOptionsJson)
                        mainHandler.post { result.success(null) }
                    }
                }
            }
            "cancelConnect" -> withService(result) { svc ->
                svc.cancelConnect()
                mainHandler.post { result.success(null) }
            }
            "disconnect" -> withService(result) { svc ->
                svc.disconnect()
                mainHandler.post { result.success(null) }
            }
            "collectStatus" -> {
                val id = call.arguments as? String ?: ""
                withService(result) { svc ->
                    val snapshot = svc.collectStatusJson(id)
                    mainHandler.post { result.success(snapshot) }
                }
            }
            "updateVpnOptions" -> {
                val json = call.arguments as? String ?: "{}"
                withService(result) { svc ->
                    svc.updateVpnOptionsJson(json)
                    mainHandler.post { result.success(null) }
                }
            }
            "startConfigServer" -> {
                val args = call.arguments as? Map<*, *>
                val url = args?.get("url") as? String ?: ""
                val hostname = args?.get("hostname") as? String
                val machineId = args?.get("machineId") as? String ?: ""
                val secureMode = args?.get("secureMode") == true
                withService(result) { svc ->
                    svc.startConfigServer(url, hostname, machineId, secureMode)
                    mainHandler.post { result.success(null) }
                }
            }
            "stopConfigServer" -> withService(result) { svc ->
                svc.stopConfigServer()
                mainHandler.post { result.success(null) }
            }
            "isConfigServerConnected" -> {
                val svc = remoteService
                if (svc == null) {
                    result.success(false)
                    return
                }
                ioExecutor.execute {
                    val connected = try { svc.isConfigServerConnected } catch (_: Throwable) { false }
                    mainHandler.post { result.success(connected) }
                }
            }
            "dumpRoute" -> {
                val id = call.arguments as? String ?: ""
                withService(result) { svc ->
                    val dump = svc.dumpRoute(id)
                    mainHandler.post { result.success(dump) }
                }
            }
            "setCoreLogLevel" -> {
                val level = call.arguments as? String ?: "info"
                withService(result) { svc ->
                    svc.setCoreLogLevel(level)
                    mainHandler.post { result.success(null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    // ---------------------------------------------------------------------
    // VPN permissions / status channel (`com.kkrainbow.easytier/vpn`)
    // ---------------------------------------------------------------------

    private fun onVpnMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "prepare" -> prepareVpn(result)
            "stop" -> withService(result) { svc ->
                svc.disconnect()
                mainHandler.post { result.success(null) }
            }
            "status" -> {
                val svc = remoteService
                if (svc == null) {
                    result.success(mapOf("running" to false))
                    return
                }
                ioExecutor.execute {
                    val map = try {
                        val obj = org.json.JSONObject(svc.vpnStatusJson)
                        mapOf(
                            "running" to obj.optBoolean("running", false),
                            "ipv4Cidr" to obj.optString("ipv4Cidr").ifEmpty { null },
                            "ipv6Cidr" to obj.optString("ipv6Cidr").ifEmpty { null },
                            "instanceId" to obj.optString("instanceId").ifEmpty { null },
                            "isAlwaysOn" to obj.optBoolean("isAlwaysOn", false),
                            "isLockdownEnabled" to obj.optBoolean("isLockdownEnabled", false),
                            "lastError" to obj.optString("lastError").ifEmpty { null },
                        )
                    } catch (_: Throwable) {
                        mapOf("running" to false)
                    }
                    mainHandler.post { result.success(map) }
                }
            }
            "requestPermission" -> requestNotificationPermission(result)
            "notificationStatus" -> result.success(notificationStatusPayload())
            "openNotificationSettings" -> {
                openNotificationSettings()
                result.success(null)
            }
            "updateNotification" -> result.success(null) // :vpn updates notification natively
            "consumeTileAction" -> result.success(null)
            "consumePendingRestore" -> result.success(null)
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

    // ---------------------------------------------------------------------
    // App channel (`com.kkrainbow.easytier/app`)
    // ---------------------------------------------------------------------

    private fun onAppMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "filesDir" -> result.success(appContext.filesDir.absolutePath)
            "cacheDir" -> result.success(appContext.cacheDir.absolutePath)
            "packageName" -> result.success(appContext.packageName)
            "appVersion" -> result.success(readAppVersion())
            "isIgnoringBatteryOptimizations" -> result.success(isIgnoringBatteryOptimizations())
            "requestIgnoreBatteryOptimizations" -> result.success(requestIgnoreBatteryOptimizations())
            "openAppSettings" -> {
                openAppSettings()
                result.success(null)
            }
            "getAutoStartOnBoot" -> withService(result) { svc ->
                val enabled = svc.isAutoStartOnBoot
                mainHandler.post { result.success(enabled) }
            }
            "setAutoStartOnBoot" -> {
                val enabled = call.arguments as? Boolean ?: false
                withService(result) { svc ->
                    svc.setAutoStartOnBoot(enabled)
                    mainHandler.post { result.success(null) }
                }
            }
            "setAutoTunnelRule" -> {
                val rule = call.arguments as? String ?: "off"
                withService(result) { svc ->
                    svc.setAutoTunnelRule(rule)
                    mainHandler.post { result.success(null) }
                }
            }
            "consumePendingImport" -> {
                val payload = pendingImportPayload
                pendingImportPayload = null
                result.success(payload)
            }
            "getNetworkTransport" -> {
                val cm = appContext.getSystemService(ConnectivityManager::class.java)
                val transport = EasyTierVpnService.transportOf(cm, cm?.activeNetwork)
                lastAppTransport = transport
                result.success(transport)
            }
            "listInstalledApps" -> listInstalledApps(result)
            "pickConfigFile" -> pickConfigFile(result)
            "saveConfigFile" -> saveConfigFile(call, result)
            else -> result.notImplemented()
        }
    }

    private fun readAppVersion(): String? = try {
        val pm = appContext.packageManager
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(appContext.packageName, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(appContext.packageName, 0)
        }
        val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        info.versionName?.let { "$it+$code" }
    } catch (_: Throwable) {
        null
    }

    private fun listInstalledApps(result: MethodChannel.Result) {
        ioExecutor.execute {
            try {
                val pm = appContext.packageManager
                val apps = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    pm.getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0L))
                } else {
                    @Suppress("DEPRECATION")
                    pm.getInstalledApplications(0)
                }
                val rows = apps
                    .filter { it.packageName != appContext.packageName }
                    .map { info ->
                        val label = try {
                            pm.getApplicationLabel(info).toString().trim()
                        } catch (_: Throwable) {
                            info.packageName
                        }.ifEmpty { info.packageName }
                        val isSystem = (info.flags and ApplicationInfo.FLAG_SYSTEM) != 0
                        mapOf(
                            "packageName" to info.packageName,
                            "label" to label,
                            "isSystem" to isSystem,
                        )
                    }
                    .sortedBy { (it["label"] as String).lowercase() }
                mainHandler.post { result.success(rows) }
            } catch (t: Throwable) {
                mainHandler.post { result.error("app_list_failed", t.message, null) }
            }
        }
    }

    private fun pickConfigFile(result: MethodChannel.Result) {
        val activity = activityRef?.get()
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            result.error("need_foreground", "open the app to select a file", null)
            return
        }
        if (pendingPickFileResult != null) {
            result.error("busy", "another file picker is open", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("text/*", "application/toml", "application/octet-stream"),
            )
        }
        pendingPickFileResult = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_PICK_CONFIG)
        } catch (t: Throwable) {
            pendingPickFileResult = null
            result.error("pick_failed", t.message, null)
        }
    }

    private fun saveConfigFile(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        val fileName = (args?.get("fileName") as? String)?.trim()?.ifEmpty { null }
            ?: "easytier.toml"
        val content = args?.get("content") as? String
        if (content == null) {
            result.error("bad_args", "content is required", null)
            return
        }
        val activity = activityRef?.get()
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            result.error("need_foreground", "open the app to save a file", null)
            return
        }
        if (pendingSaveFileResult != null) {
            result.error("busy", "another save dialog is open", null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "text/plain"
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        pendingSaveFileResult = result
        pendingSaveContent = content
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_SAVE_CONFIG)
        } catch (t: Throwable) {
            pendingSaveFileResult = null
            pendingSaveContent = null
            result.error("save_failed", t.message, null)
        }
    }

    private fun readPickedUri(uri: Uri, result: MethodChannel.Result) {
        ioExecutor.execute {
            try {
                val name = queryDisplayName(uri) ?: uri.lastPathSegment ?: "config.toml"
                val text = appContext.contentResolver.openInputStream(uri)?.use { stream ->
                    val bytes = stream.readBytes()
                    if (bytes.size > MAX_CONFIG_BYTES) {
                        throw IllegalStateException("File is larger than 1 MB")
                    }
                    bytes.toString(Charsets.UTF_8)
                } ?: throw IllegalStateException("Could not open selected file")
                mainHandler.post {
                    result.success(mapOf("name" to name, "content" to text))
                }
            } catch (t: Throwable) {
                mainHandler.post { result.error("read_failed", t.message, null) }
            }
        }
    }

    private fun writeUri(uri: Uri, content: String, result: MethodChannel.Result) {
        ioExecutor.execute {
            try {
                appContext.contentResolver.openOutputStream(uri, "wt")?.use { stream ->
                    stream.write(content.toByteArray(Charsets.UTF_8))
                } ?: throw IllegalStateException("Could not open destination file")
                mainHandler.post { result.success(true) }
            } catch (t: Throwable) {
                mainHandler.post { result.error("write_failed", t.message, null) }
            }
        }
    }

    private fun queryDisplayName(uri: Uri): String? = try {
        appContext.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }
    } catch (_: Throwable) {
        null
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

    private fun registerAppNetworkMonitor() {
        if (appNetworkCallback != null) return
        val cm = appContext.getSystemService(ConnectivityManager::class.java) ?: return
        lastAppTransport = EasyTierVpnService.transportOf(cm, cm.activeNetwork)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val next = EasyTierVpnService.transportOf(cm, network)
                if (next != lastAppTransport) {
                    lastAppTransport = next
                    mainHandler.removeCallbacks(emitAppNetworkChange)
                    mainHandler.postDelayed(emitAppNetworkChange, NETWORK_DEBOUNCE_MS)
                }
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                val next = EasyTierVpnService.transportOf(cm, network)
                if (next != lastAppTransport) {
                    lastAppTransport = next
                    mainHandler.removeCallbacks(emitAppNetworkChange)
                    mainHandler.postDelayed(emitAppNetworkChange, NETWORK_DEBOUNCE_MS)
                }
            }

            override fun onLost(network: Network) {
                val next = EasyTierVpnService.transportOf(cm, cm.activeNetwork)
                if (next != lastAppTransport) {
                    lastAppTransport = next
                    mainHandler.removeCallbacks(emitAppNetworkChange)
                    mainHandler.postDelayed(emitAppNetworkChange, NETWORK_DEBOUNCE_MS)
                }
            }
        }
        try {
            cm.registerDefaultNetworkCallback(callback)
            appNetworkCallback = callback
        } catch (t: Throwable) {
            Log.w(TAG, "could not register app network monitor", t)
        }
    }

    private fun unregisterAppNetworkMonitor() {
        val cb = appNetworkCallback ?: return
        appNetworkCallback = null
        try {
            appContext.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb)
        } catch (_: Throwable) {
        }
    }

    fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        val data = intent.data ?: return
        if (action != Intent.ACTION_VIEW) return

        if (data.scheme == "easytier") {
            val rawToml = data.getQueryParameter("toml")
                ?: data.getQueryParameter("config")
            if (!rawToml.isNullOrBlank()) {
                val payload = mapOf("name" to "easytier.toml", "content" to rawToml)
                pendingImportPayload = payload
                eventSink?.success(mapOf("type" to "pendingImport") + payload)
            }
            return
        }

        if (data.scheme == "content" || data.scheme == "file") {
            ioExecutor.execute {
                try {
                    val name = queryDisplayName(data) ?: data.lastPathSegment ?: "imported.toml"
                    val text = appContext.contentResolver.openInputStream(data)?.use { stream ->
                        val bytes = stream.readBytes()
                        if (bytes.size > MAX_CONFIG_BYTES) return@execute
                        bytes.toString(Charsets.UTF_8)
                    } ?: return@execute
                    val payload = mapOf("name" to name, "content" to text)
                    mainHandler.post {
                        pendingImportPayload = payload
                        eventSink?.success(mapOf("type" to "pendingImport") + payload)
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "failed reading opened config URI: ${t.message}")
                }
            }
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }
}
