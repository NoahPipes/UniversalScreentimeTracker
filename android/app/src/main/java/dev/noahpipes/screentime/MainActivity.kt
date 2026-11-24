package dev.noahpipes.screentime

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.text.InputType
import android.text.format.DateUtils
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import java.time.LocalDate

class MainActivity : Activity() {

    private lateinit var prefs: Prefs
    private lateinit var status: TextView
    private lateinit var preview: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)

        val pad = (16 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
        }

        fun label(text: String) = TextView(this).apply { this.text = text; setPadding(0, pad, 0, pad / 4) }
        fun button(text: String, onClick: () -> Unit) = Button(this).apply {
            this.text = text
            setOnClickListener { onClick() }
        }

        val serverField = EditText(this).apply {
            setText(prefs.server)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            isSingleLine = true
        }
        val tokenField = EditText(this).apply {
            setText(prefs.token)
            hint = "st_…"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            isSingleLine = true
        }

        status = TextView(this).apply { setPadding(0, pad, 0, pad) }
        preview = TextView(this).apply { setPadding(0, pad, 0, 0) }

        root.addView(label("Server"))
        root.addView(serverField)
        root.addView(label("Device token"))
        root.addView(tokenField)
        root.addView(button("Save and sync") {
            prefs.server = serverField.text.toString().trim()
            prefs.token = tokenField.text.toString().trim()
            SyncWorker.schedule(this)
            SyncWorker.syncNow(this)
            Toast.makeText(this, "Saved. Syncing…", Toast.LENGTH_SHORT).show()
            status.postDelayed({ refresh() }, 4000)
        })
        root.addView(status)
        root.addView(button("Grant usage access") {
            startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
        })
        root.addView(button("Website tracking (optional)") {
            // Sideloaded apps on Android 13+: if the switch is greyed out, go to App info > ⋮ >
            // "Allow restricted settings" first.
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        })
        root.addView(button("Battery: set to Unrestricted") {
            // Opens this app's settings page; choose Battery > Unrestricted so hourly syncs keep running.
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
        })
        root.addView(button("Sync now") {
            SyncWorker.syncNow(this)
            status.postDelayed({ refresh() }, 4000)
        })
        root.addView(preview)

        setContentView(ScrollView(this).apply { addView(root) })
    }

    override fun onResume() {
        super.onResume()
        if (prefs.token.isNotBlank()) SyncWorker.schedule(this)
        refresh()
    }

    private fun refresh() {
        val access = Permissions.hasUsageAccess(this)
        val last = prefs.lastSync
        status.text = buildString {
            append(if (access) "Usage access: on" else "Usage access: OFF (tap the button below)")
            append(if (Permissions.hasSiteTracking(this@MainActivity)) "\nWebsite tracking: on" else "\nWebsite tracking: off")
            append("\nLast sync: ")
            append(if (last == 0L) "never" else DateUtils.getRelativeTimeSpanString(last))
            if (prefs.lastResult.isNotBlank()) append(" (${prefs.lastResult})")
        }

        if (!access) {
            preview.visibility = View.GONE
            return
        }
        preview.visibility = View.VISIBLE
        Thread {
            val usage = UsageCollector(this).collect(LocalDate.now())
            val total = usage.apps.sumOf { it.seconds }
            val text = buildString {
                append("Today on this phone: ${fmt(total)} · ${usage.unlocks} unlocks\n\n")
                usage.apps.take(10).forEach { append("${it.label}: ${fmt(it.seconds)}\n") }
                if (usage.sites.isNotEmpty()) {
                    append("\nWebsites:\n")
                    usage.sites.sortedByDescending { it.seconds }.take(5).forEach { append("${it.domain}: ${fmt(it.seconds)}\n") }
                }
            }
            runOnUiThread { preview.text = text }
        }.start()
    }

    private fun fmt(sec: Long): String {
        val h = sec / 3600
        val m = (sec % 3600) / 60
        return if (h > 0) "${h}h ${m}m" else "${m}m"
    }
}
