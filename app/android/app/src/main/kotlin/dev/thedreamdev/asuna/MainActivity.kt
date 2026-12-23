package dev.thedreamdev.asuna

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * The app's only activity, plus the small bridge the floating call bubble
 * needs from the main isolate: bringing Asuna back to the front when the
 * bubble is tapped. The overlay itself is drawn by flutter_overlay_window's
 * service, not here.
 */
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
}
