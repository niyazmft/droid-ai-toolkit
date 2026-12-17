package dev.droidai.launcher

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * One dismissible alert when a tool stops by itself.
 *
 * The supervisor's permanent notification is deliberately quiet (IMPORTANCE_LOW) and never
 * alerts; that is right for "watching", wrong for "your gateway is down". This is a second,
 * separate notification so a stop is news without turning the permanent one into a noisemaker.
 *
 * It is posted only after the grace period in [SupervisorService], never for a tool the user
 * stopped from the app, and tapping it opens that tool's card.
 */
internal object StopAlerts {
    private const val CHANNEL = "tool_stopped"
    private const val BASE_ID = 700

    fun notify(
        context: Context,
        tool: String,
    ) {
        if (tool.isBlank()) return
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = context.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL,
                        "Tool stopped",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply { description = "A background tool stopped by itself." },
                )
            }
        }

        val id = idFor(tool)
        val open =
            PendingIntent.getActivity(
                context,
                id,
                Intent(context, MainActivity::class.java)
                    .putExtra(EXTRA_TOOL, tool)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val name = ToolCatalog.shortTitle(tool)
        val notification =
            NotificationCompat
                .Builder(context, CHANNEL)
                .setContentTitle("$name stopped")
                .setContentText("Tap to open its card and start it.")
                .setStyle(
                    NotificationCompat
                        .BigTextStyle()
                        .bigText("$name stopped by itself. Tap to open its card and start it again."),
                ).setSmallIcon(android.R.drawable.stat_sys_warning)
                .setPriority(NotificationCompat.PRIORITY_DEFAULT)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setContentIntent(open)
                // Some OEM shades (EMUI on the test device) treat a tap on a grouped child as
                // the group's intent and lose the tool extra. An explicit action still works.
                .addAction(0, "Open", open)
                .build()
        runCatching { manager.notify(id, notification) }
    }

    fun cancel(
        context: Context,
        tool: String,
    ) {
        if (tool.isBlank()) return
        runCatching { NotificationManagerCompat.from(context).cancel(idFor(tool)) }
    }

    private fun idFor(tool: String): Int = BASE_ID + (tool.hashCode() and 0x7fffffff) % 500
}
