package dev.noahpipes.screentime

import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId

data class AppUsage(val packageName: String, val label: String, val seconds: Long)
data class SiteUsage(val domain: String, val seconds: Long)

data class DayUsage(
    val day: LocalDate,
    val apps: List<AppUsage>,
    val sites: List<SiteUsage>,
    val hours: LongArray, // seconds of use in each hour 0..23
    val unlocks: Int,
)

/**
 * Computes foreground time for one local calendar day from the raw usage events, the same way
 * Digital Wellbeing does, rather than the coarser aggregated stats (which can spill time across
 * day boundaries). Website time comes from splitting browser foreground time by the domain
 * timeline that [SiteWatcherService] records.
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

    private class Interval(val pkg: String, val start: Long, val end: Long)

    fun collect(day: LocalDate, zone: ZoneId = ZoneId.systemDefault()): DayUsage {
        val dayStart = day.atStartOfDay(zone).toInstant().toEpochMilli()
        val dayEnd = minOf(day.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli(), System.currentTimeMillis())
        if (dayEnd <= dayStart) return DayUsage(day, emptyList(), emptyList(), LongArray(24), 0)

        val intervals = ArrayList<Interval>()
        var unlocks = 0
        fun add(pkg: String, from: Long, to: Long) {
            val a = maxOf(from, dayStart)
            val b = minOf(to, dayEnd)
            if (b > a && pkg !in excluded) intervals.add(Interval(pkg, a, b))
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
                UsageEvents.Event.KEYGUARD_HIDDEN -> if (t >= dayStart) unlocks++
            }
        }
        // Still in the foreground right now.
        current?.let { add(it, currentStart, dayEnd) }

        // Per app
        val perApp = HashMap<String, Long>()
        for (iv in intervals) perApp[iv.pkg] = (perApp[iv.pkg] ?: 0L) + (iv.end - iv.start)
        val apps = perApp.map { (pkg, ms) -> AppUsage(pkg, label(pkg), ms / 1000) }
            .filter { it.seconds >= 1 }
            .sortedByDescending { it.seconds }

        // Per hour of day
        val hoursMs = LongArray(24)
        for (iv in intervals) {
            var t = iv.start
            while (t < iv.end) {
                val zdt = Instant.ofEpochMilli(t).atZone(zone)
                val nextHour = zdt.withMinute(0).withSecond(0).withNano(0).plusHours(1).toInstant().toEpochMilli()
                val segEnd = minOf(iv.end, nextHour)
                hoursMs[zdt.hour] += segEnd - t
                t = segEnd
            }
        }
        val hours = LongArray(24) { minOf(3600L, hoursMs[it] / 1000) }

        // Per website: walk each browser interval through that browser's domain timeline.
        val perSite = HashMap<String, Long>()
        val timeline = SiteLog(context).read().groupBy { it.pkg }
        for (iv in intervals) {
            val changes = timeline[iv.pkg] ?: continue
            for ((i, c) in changes.withIndex()) {
                val from = maxOf(c.ts, iv.start)
                val to = minOf(changes.getOrNull(i + 1)?.ts ?: Long.MAX_VALUE, iv.end)
                if (to > from && c.domain.isNotEmpty()) perSite[c.domain] = (perSite[c.domain] ?: 0L) + (to - from)
            }
        }
        val sites = perSite.map { (d, ms) -> SiteUsage(d, ms / 1000) }.filter { it.seconds >= 1 }

        return DayUsage(day, apps, sites, hours, unlocks)
    }

    private fun label(pkg: String): String = try {
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
    } catch (_: PackageManager.NameNotFoundException) {
        pkg
    }
}
