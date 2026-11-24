package dev.noahpipes.screentime

import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import java.time.LocalDate
import java.time.ZoneId

data class AppUsage(val packageName: String, val label: String, val seconds: Long)

/**
 * Computes foreground time per app for one local calendar day from the raw usage events,
 * the same way Digital Wellbeing does, rather than the coarser aggregated stats
 * (which can spill time across day boundaries).
 */
class UsageCollector(private val context: Context) {

    private val usm = context.getSystemService(UsageStatsManager::class.java)
    private val pm = context.packageManager

    // The launcher and system UI aren't "using an app", so they're excluded.
    private val excluded: Set<String> by lazy {
        val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        val launchers = pm.queryIntentActivities(home, PackageManager.MATCH_DEFAULT_ONLY)
            .map { it.activityInfo.packageName }
        (launchers + "com.android.systemui").toSet()
    }

    fun collect(day: LocalDate, zone: ZoneId = ZoneId.systemDefault()): List<AppUsage> {
        val dayStart = day.atStartOfDay(zone).toInstant().toEpochMilli()
        val dayEnd = minOf(day.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli(), System.currentTimeMillis())
        if (dayEnd <= dayStart) return emptyList()

        val totals = HashMap<String, Long>()
        fun add(pkg: String, from: Long, to: Long) {
            val a = maxOf(from, dayStart)
            val b = minOf(to, dayEnd)
            if (b > a) totals[pkg] = (totals[pkg] ?: 0L) + (b - a)
        }

        // Start a little before midnight to catch an app that was already open when the day began.
        val events = usm.queryEvents(dayStart - 3 * 3600_000L, dayEnd)
        val e = UsageEvents.Event()
        var current: String? = null
        var currentStart = 0L

        while (events.hasNextEvent()) {
            events.getNextEvent(e)
            val t = e.timeStamp
            when (e.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> {
                    current?.let { add(it, currentStart, t) }
                    current = e.packageName
                    currentStart = t
                }
                UsageEvents.Event.ACTIVITY_PAUSED, UsageEvents.Event.ACTIVITY_STOPPED -> {
                    if (current == e.packageName) {
                        add(current!!, currentStart, t)
                        current = null
                    }
                }
                UsageEvents.Event.SCREEN_NON_INTERACTIVE, UsageEvents.Event.KEYGUARD_SHOWN,
                UsageEvents.Event.DEVICE_SHUTDOWN -> {
                    current?.let { add(it, currentStart, t) }
                    current = null
                }
            }
        }
        // Still in the foreground right now.
        current?.let { add(it, currentStart, dayEnd) }

        return totals
            .filterKeys { it !in excluded }
            .map { (pkg, ms) -> AppUsage(pkg, label(pkg), ms / 1000) }
            .filter { it.seconds >= 1 }
            .sortedByDescending { it.seconds }
    }

    private fun label(pkg: String): String = try {
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
    } catch (_: PackageManager.NameNotFoundException) {
        pkg
    }
}
