package dev.thedreamdev.asuna.widget

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The app -> home-screen widget bridge (`asuna/widget`).
 *
 * The widget is a RemoteViews surface, so only the native side can draw it;
 * Flutter pushes what it knows (the daemon status and the last reply) here,
 * this stores it and redraws every placed widget. Kept deliberately small:
 * the widget must show something sensible after a reboot too, so the stored
 * values are the widget's only state and its defaults are its fallbacks.
 */
class WidgetBridge(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "asuna/widget"
        const val PREFS = "asuna_widget"
        const val KEY_STATUS = "status"
        const val KEY_LAST_REPLY = "last_reply"
    }

    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "publish" -> {
                val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                val editor = prefs.edit()
                call.argument<String>("status")?.let { editor.putString(KEY_STATUS, it) }
                call.argument<String>("lastReply")?.let { editor.putString(KEY_LAST_REPLY, it) }
                editor.apply()
                AsunaWidgetProvider.refreshAll(context)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }
}
