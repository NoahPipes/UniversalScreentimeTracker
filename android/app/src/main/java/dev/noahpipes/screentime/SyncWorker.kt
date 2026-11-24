package dev.noahpipes.screentime

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.time.LocalDate
import java.util.concurrent.TimeUnit

/** Uploads today's and yesterday's per-app totals. Runs about once an hour. */
class SyncWorker(context: Context, params: WorkerParameters) : Worker(context, params) {

    override fun doWork(): Result {
        val prefs = Prefs(applicationContext)
        val server = prefs.server.trimEnd('/')
        val token = prefs.token
        if (server.isBlank() || token.isBlank()) return Result.failure()
        if (!Permissions.hasUsageAccess(applicationContext)) {
            prefs.lastResult = "Usage access is off"
            return Result.failure()
        }

        val collector = UsageCollector(applicationContext)
        val today = LocalDate.now()
        val days = JSONArray()
        for (day in listOf(today.minusDays(1), today)) {
            val usage = collector.collect(day)
            val apps = JSONArray()
            usage.apps.forEach {
                apps.put(JSONObject().put("id", it.packageName).put("name", it.label).put("seconds", it.seconds))
            }
            val sites = JSONArray()
            usage.sites.forEach { sites.put(JSONObject().put("domain", it.domain).put("seconds", it.seconds)) }
            val hours = JSONArray()
            usage.hours.forEach { hours.put(it) }
            days.put(
                JSONObject().put("day", day.toString()).put("apps", apps).put("sites", sites)
                    .put("hours", hours).put("unlocks", usage.unlocks)
            )
        }
        SiteLog(applicationContext).prune(3 * 24 * 3600_000L)
        val body = JSONObject().put("days", days).toString().toByteArray(Charsets.UTF_8)

        return try {
            val conn = (URL("$server/api/ingest").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 15_000
                readTimeout = 30_000
                doOutput = true
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setRequestProperty("Authorization", "Bearer $token")
            }
            conn.outputStream.use { it.write(body) }
            val code = conn.responseCode
            conn.disconnect()
            when (code) {
                in 200..299 -> {
                    prefs.lastSync = System.currentTimeMillis()
                    prefs.lastResult = "OK"
                    Result.success()
                }
                401 -> {
                    prefs.lastResult = "Server rejected the device token"
                    Result.failure()
                }
                else -> {
                    prefs.lastResult = "Server error $code"
                    Result.retry()
                }
            }
        } catch (e: Exception) {
            prefs.lastResult = "Network error: ${e.message}"
            Result.retry()
        }
    }

    companion object {
        private const val PERIODIC = "screentime-sync"
        private const val NOW = "screentime-sync-now"
        private val network = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        fun schedule(context: Context) {
            val req = PeriodicWorkRequestBuilder<SyncWorker>(1, TimeUnit.HOURS)
                .setConstraints(network)
                .build()
            WorkManager.getInstance(context)
                .enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.UPDATE, req)
        }

        fun syncNow(context: Context) {
            val req = OneTimeWorkRequestBuilder<SyncWorker>().setConstraints(network).build()
            WorkManager.getInstance(context).enqueueUniqueWork(NOW, ExistingWorkPolicy.REPLACE, req)
        }
    }
}
