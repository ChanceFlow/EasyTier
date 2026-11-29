package com.kkrainbow.easytier_flutter

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.util.Log

/**
 * Background JobScheduler service running in `:vpn` to react to cellular /
 * general network availability for Auto-Tunnel even when the UI process is dead.
 */
class AutoTunnelJobService : JobService() {

    companion object {
        private const val TAG = "AutoTunnelJobService"
        private const val JOB_ID = 0x455401

        fun syncSchedule(context: Context, rule: String) {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
            if (rule == "off") {
                scheduler.cancel(JOB_ID)
                return
            }
            val networkType = when (rule) {
                "cellularOnly" -> JobInfo.NETWORK_TYPE_CELLULAR
                else -> JobInfo.NETWORK_TYPE_ANY
            }
            val job = JobInfo.Builder(
                JOB_ID,
                ComponentName(context, AutoTunnelJobService::class.java),
            )
                .setRequiredNetworkType(networkType)
                .setPersisted(true)
                .build()
            try {
                scheduler.schedule(job)
            } catch (t: Throwable) {
                Log.w(TAG, "could not schedule AutoTunnel job", t)
            }
        }
    }

    override fun onStartJob(params: JobParameters?): Boolean {
        val rule = VpnStateStore.getAutoTunnelRule(this)
        if (rule == "off") return false
        if (EasyTierVpnService.isTunnelOrCoreRunning()) return false
        if (VpnService.prepare(this) != null) return false

        val intent = Intent(this, EasyTierVpnService::class.java).apply {
            action = EasyTierVpnService.ACTION_AUTO_TUNNEL
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            Log.i(TAG, "triggered :vpn from AutoTunnelJobService (rule=$rule)")
        } catch (t: Throwable) {
            Log.w(TAG, "AutoTunnel FGS start blocked: ${t.message}")
        }
        return false
    }

    override fun onStopJob(params: JobParameters?): Boolean = false
}
