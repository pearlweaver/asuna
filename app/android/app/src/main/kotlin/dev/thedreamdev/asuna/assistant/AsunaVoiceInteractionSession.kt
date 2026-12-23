package dev.thedreamdev.asuna.assistant

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.service.voice.VoiceInteractionSession
import dev.thedreamdev.asuna.MainActivity

/**
 * The session behind a Home long-press.
 *
 * Android's assist gesture is supposed to show an in-place session UI; Asuna's
 * assistant surface is the Flutter quick sheet, so the session just starts
 * [MainActivity] with the quick-sheet launch extra and hides itself. The
 * activity is singleTop, so an already-running app receives it through
 * `onNewIntent` instead of stacking a second copy.
 */
class AsunaVoiceInteractionSession(context: Context) :
    VoiceInteractionSession(context) {

    override fun onShow(args: Bundle?, showFlags: Int) {
        super.onShow(args, showFlags)
        val intent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_ASSIST
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra(AssistantBridge.EXTRA_LAUNCH_KIND, AssistantBridge.KIND_QUICK_SHEET)
        }
        context.startActivity(intent)
        hide()
    }
}
