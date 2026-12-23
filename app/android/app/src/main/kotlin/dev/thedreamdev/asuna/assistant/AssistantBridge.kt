package dev.thedreamdev.asuna.assistant

import android.app.Activity
import android.app.role.RoleManager
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The platform half of the assistant surfaces: the launch intents (assist,
 * selected text, share), the default-assistant role and MediaProjection
 * screenshots.
 *
 * The Flutter side never talks to Android directly; everything goes through
 * one method channel (`asuna/assistant`), so `AssistantPlatform` can be faked
 * in tests. Intents that arrive while Flutter is not listening are kept in
 * [pendingLaunch] and delivered by the next `initialLaunch` call.
 */
class AssistantBridge(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "asuna/assistant"
        const val EXTRA_LAUNCH_KIND = "dev.thedreamdev.asuna.LAUNCH_KIND"
        const val KIND_QUICK_SHEET = "quick-sheet"
        const val KIND_PROCESS_TEXT = "process-text"
        const val KIND_SEND = "send"

        private const val REQUEST_ASSISTANT_ROLE = 7101
        private const val REQUEST_SCREEN_CAPTURE = 7102
    }

    private val channel = MethodChannel(messenger, CHANNEL)

    /** An intent that arrived before Flutter could receive it. */
    private var pendingLaunch: Map<String, Any?>? = parseIntent(activity.intent)

    /** Whether Flutter has started listening on the channel. */
    private var flutterReady = false

    /** The Flutter result waiting on the role dialog. */
    private var pendingRole: MethodChannel.Result? = null

    /** The Flutter result waiting on the screenshot consent dialog. */
    private var pendingCapture: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialLaunch" -> {
                flutterReady = true
                result.success(pendingLaunch)
                pendingLaunch = null
            }
            "assistantRoleHeld" -> result.success(isAssistantRoleHeld())
            "requestAssistantRole" -> requestAssistantRole(result)
            "openAssistantSettings" -> {
                openAssistantSettings()
                result.success(null)
            }
            "captureScreenshot" -> requestScreenshot(result)
            "finishWithText" -> {
                val text = call.argument<String>("text") ?: ""
                activity.setResult(
                    Activity.RESULT_OK,
                    Intent().putExtra(Intent.EXTRA_PROCESS_TEXT, text),
                )
                activity.finish()
                result.success(null)
            }
            "finish" -> {
                activity.finish()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** A new intent while the activity is already running. */
    fun onNewIntent(intent: Intent?) {
        if (intent == null) return
        val launch = parseIntent(intent) ?: return
        if (flutterReady) {
            channel.invokeMethod("launch", launch)
        } else {
            pendingLaunch = launch
        }
    }

    /** Routes the results of the role and screen-capture dialogs. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQUEST_ASSISTANT_ROLE -> {
                pendingRole?.success(resultCode == Activity.RESULT_OK && isAssistantRoleHeld())
                pendingRole = null
                return true
            }
            REQUEST_SCREEN_CAPTURE -> {
                val result = pendingCapture
                pendingCapture = null
                if (resultCode != Activity.RESULT_OK || data == null) {
                    result?.success(null)
                } else {
                    ScreenCaptureService.capture(
                        activity,
                        resultCode,
                        data,
                    ) { base64Png -> result?.success(base64Png) }
                }
                return true
            }
        }
        return false
    }

    private fun isAssistantRoleHeld(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val roles = activity.getSystemService(RoleManager::class.java) ?: return false
        return roles.isRoleAvailable(RoleManager.ROLE_ASSISTANT) &&
            roles.isRoleHeld(RoleManager.ROLE_ASSISTANT)
    }

    private fun requestAssistantRole(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val roles = activity.getSystemService(RoleManager::class.java)
            if (roles != null && roles.isRoleAvailable(RoleManager.ROLE_ASSISTANT)) {
                if (roles.isRoleHeld(RoleManager.ROLE_ASSISTANT)) {
                    result.success(true)
                    return
                }
                pendingRole = result
                activity.startActivityForResult(
                    roles.createRequestRoleIntent(RoleManager.ROLE_ASSISTANT),
                    REQUEST_ASSISTANT_ROLE,
                )
                return
            }
        }
        // No role manager (older Android) or no assistant role on this build:
        // send the user to the system's assistant settings instead and report
        // that the role is not held yet.
        openAssistantSettings()
        result.success(false)
    }

    private fun openAssistantSettings() {
        val intent = Intent(Settings.ACTION_VOICE_INPUT_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            activity.startActivity(intent)
        } catch (_: Exception) {
            activity.startActivity(
                Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    private fun requestScreenshot(result: MethodChannel.Result) {
        if (pendingCapture != null) {
            result.error("busy", "a screenshot request is already running", null)
            return
        }
        pendingCapture = result
        val projection =
            activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        activity.startActivityForResult(
            projection.createScreenCaptureIntent(),
            REQUEST_SCREEN_CAPTURE,
        )
    }

    /** Reads what an incoming intent asks the assistant to do. */
    private fun parseIntent(intent: Intent?): Map<String, Any?>? {
        if (intent == null) return null
        val explicitKind = intent.getStringExtra(EXTRA_LAUNCH_KIND)
        if (explicitKind != null) {
            return mapOf("kind" to explicitKind, "text" to intent.getStringExtra(Intent.EXTRA_TEXT))
        }
        return when (intent.action) {
            Intent.ACTION_ASSIST -> mapOf("kind" to KIND_QUICK_SHEET, "text" to null)
            Intent.ACTION_PROCESS_TEXT -> mapOf(
                "kind" to KIND_PROCESS_TEXT,
                "text" to intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString(),
            )
            Intent.ACTION_SEND -> when {
                intent.type?.startsWith("text/") == true -> mapOf(
                    "kind" to KIND_SEND,
                    "text" to intent.getStringExtra(Intent.EXTRA_TEXT),
                )
                // A shared image has no text channel into the daemon's
                // `/api/text`; the quick sheet's own screenshot path is the
                // supported image route. The sheet opens so the user can add
                // a note, and the image is dropped with an explanation.
                intent.type?.startsWith("image/") == true ->
                    mapOf("kind" to KIND_SEND, "text" to null, "droppedImage" to true)
                else -> null
            }
            else -> null
        }
    }
}
