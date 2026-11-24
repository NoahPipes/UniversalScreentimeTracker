package dev.noahpipes.screentime

import android.accessibilityservice.AccessibilityService
import android.content.Context
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.io.File

/**
 * Optional accessibility service that notes which website each supported browser is showing.
 * It reads only the browser's address bar, keeps only the domain, and writes a line to
 * [SiteLog] when the domain changes. It does not read page content, keystrokes or other apps.
 */
class SiteWatcherService : AccessibilityService() {

    private val lastDomain = HashMap<String, String>()
    private val log by lazy { SiteLog(this) }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val pkg = event?.packageName?.toString() ?: return
        val barIds = BROWSERS[pkg] ?: return
        val root = rootInActiveWindow ?: return
        if (root.packageName?.toString() != pkg) return

        var text: String? = null
        for (id in barIds) {
            val node = root.findAccessibilityNodeInfosByViewId(id).firstOrNull() ?: continue
            // While the address bar is focused you're typing a search, not on that site yet.
            if (node.isFocused) return
            text = node.text?.toString()
            if (!text.isNullOrBlank()) break
        }
        val domain = text?.let { SiteLog.domainOf(it) } ?: return
        if (lastDomain[pkg] == domain) return
        lastDomain[pkg] = domain
        log.append(System.currentTimeMillis(), pkg, domain)
    }

    override fun onInterrupt() {}

    companion object {
        /** Browser package -> view ids of its address bar (several, since browsers rename them). */
        val BROWSERS = mapOf(
            "com.android.chrome" to listOf("com.android.chrome:id/url_bar"),
            "com.sec.android.app.sbrowser" to listOf(
                "com.sec.android.app.sbrowser:id/location_bar_edit_text",
                "com.sec.android.app.sbrowser:id/custom_tab_toolbar_url_bar_text",
            ),
            "com.microsoft.emmx" to listOf("com.microsoft.emmx:id/url_bar"),
            "com.brave.browser" to listOf("com.brave.browser:id/url_bar"),
            "org.mozilla.firefox" to listOf(
                "org.mozilla.firefox:id/mozac_browser_toolbar_url_view",
                "org.mozilla.firefox:id/url_bar_title",
            ),
            "com.duckduckgo.mobile.android" to listOf("com.duckduckgo.mobile.android:id/omnibarTextInput"),
        )
    }
}

data class SiteChange(val ts: Long, val pkg: String, val domain: String)

/** Append-only "timestamp, browser, domain" log in app storage, trimmed to the last few days. */
class SiteLog(context: Context) {
    private val file = File(context.filesDir, "sites.log")

    @Synchronized
    fun append(ts: Long, pkg: String, domain: String) {
        file.appendText("$ts\t$pkg\t$domain\n")
    }

    @Synchronized
    fun read(): List<SiteChange> {
        if (!file.exists()) return emptyList()
        return file.readLines().mapNotNull { line ->
            val p = line.split('\t')
            val ts = p.getOrNull(0)?.toLongOrNull() ?: return@mapNotNull null
            if (p.size == 3) SiteChange(ts, p[1], p[2]) else null
        }.sortedBy { it.ts }
    }

    /** Drops entries older than [keepMs], but keeps the latest one per browser so its current site isn't lost. */
    @Synchronized
    fun prune(keepMs: Long) {
        val cutoff = System.currentTimeMillis() - keepMs
        val all = read()
        val latestOld = all.filter { it.ts < cutoff }.groupBy { it.pkg }.mapValues { it.value.last() }.values
        val kept = (latestOld + all.filter { it.ts >= cutoff }).sortedBy { it.ts }
        file.writeText(kept.joinToString("") { "${it.ts}\t${it.pkg}\t${it.domain}\n" })
    }

    companion object {
        private val HOST = Regex("^[a-z0-9-]+(\\.[a-z0-9-]+)+$")

        /** "https://www.YouTube.com/watch?v=1" or "youtube.com" -> "youtube.com"; null for search text. */
        fun domainOf(text: String): String? {
            val s = text.trim().lowercase()
                .replace(Regex("^[a-z][a-z0-9+.-]*://"), "")
                .split('/', '?', '#', ':')[0]
                .removePrefix("www.")
            return if (s.length <= 253 && HOST.matches(s)) s else null
        }
    }
}
