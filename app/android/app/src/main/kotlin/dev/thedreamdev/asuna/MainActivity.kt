package dev.thedreamdev.asuna

import android.content.Intent
import dev.thedreamdev.asuna.assistant.AssistantBridge
import dev.thedreamdev.asuna.widget.WidgetBridge
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * The app's only activity: the main UI, the assistant surfaces (quick sheet,
 * selected text, share) and the floating call bubble's "bring to front"
 * bridge.
 */
class MainActivity : FlutterActivity() {
    private var assistant: AssistantBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        assistant = AssistantBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        WidgetBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "asuna/call_overlay")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "bringToFront" -> {
                        // The activity still exists (paused) while the call
                        // runs, so reorder instead of stacking a second copy;
                        // singleTop keeps one instance either way.
                        startActivity(
                            Intent(this, MainActivity::class.java).apply {
                                addFlags(
                                    Intent.FLAG_ACTIVITY_NEW_TASK or
                                        Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
                                )
                            }
                        )
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        assistant?.onNewIntent(intent)
    }

    @Deprecated("FlutterActivity still routes through the legacy callback")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (assistant?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }
}
