package dev.thedreamdev.asuna.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import dev.thedreamdev.asuna.MainActivity
import dev.thedreamdev.asuna.R
import dev.thedreamdev.asuna.assistant.AssistantBridge

/**
 * The home-screen widget: the daemon status, the last reply, and two ways in.
 *
 * Tapping the body opens Asuna; tapping the mic opens the assistant quick
 * sheet directly (the same launch extra the assistant surfaces use). The
 * native provider is the whole implementation - a Flutter package would still
 * need this RemoteViews layout and a second isolate to draw it, so it would
 * add a dependency without removing code. The app pushes status/reply text
 * through [WidgetBridge]; the widget itself only reads what was stored.
 */
class AsunaWidgetProvider : AppWidgetProvider() {

    companion object {
        /** Redraws every placed widget after the app published new text. */
        fun refreshAll(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(
                ComponentName(context, AsunaWidgetProvider::class.java),
            )
            ids.forEach { update(context, manager, it) }
        }

        private fun update(context: Context, manager: AppWidgetManager, id: Int) {
            val prefs = context.getSharedPreferences(
                WidgetBridge.PREFS,
                Context.MODE_PRIVATE,
            )
            val views = RemoteViews(context.packageName, R.layout.asuna_widget)
            views.setTextViewText(
                R.id.widget_status,
                prefs.getString(WidgetBridge.KEY_STATUS, null) ?: "Asuna",
            )
            views.setTextViewText(
                R.id.widget_reply,
                prefs.getString(WidgetBridge.KEY_LAST_REPLY, null) ?: "No reply yet",
            )
            views.setOnClickPendingIntent(R.id.widget_root, openIntent(context, null))
            views.setOnClickPendingIntent(
                R.id.widget_mic,
                openIntent(context, AssistantBridge.KIND_QUICK_SHEET),
            )
            manager.updateAppWidget(id, views)
        }

        /** Opens the app, or the quick sheet when [kind] is given. */
        private fun openIntent(context: Context, kind: String?): PendingIntent {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP
                )
                if (kind != null) putExtra(AssistantBridge.EXTRA_LAUNCH_KIND, kind)
            }
            return PendingIntent.getActivity(
                context,
                kind?.hashCode() ?: 0,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        appWidgetIds.forEach { update(context, appWidgetManager, it) }
    }
}
