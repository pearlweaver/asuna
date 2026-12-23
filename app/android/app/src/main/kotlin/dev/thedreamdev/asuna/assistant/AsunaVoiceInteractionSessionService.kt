package dev.thedreamdev.asuna.assistant

import android.os.Bundle
import android.service.voice.VoiceInteractionSession
import android.service.voice.VoiceInteractionSessionService

/** Creates one [AsunaVoiceInteractionSession] per assist gesture. */
class AsunaVoiceInteractionSessionService : VoiceInteractionSessionService() {
    override fun onNewSession(args: Bundle?): VoiceInteractionSession =
        AsunaVoiceInteractionSession(this)
}
