package dev.thedreamdev.asuna.assistant

import android.content.Intent
import android.speech.RecognitionService
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer

/**
 * A placeholder recognition service, required by the voice-interaction
 * manifest entry.
 *
 * Asuna never recognizes speech on the device: the quick sheet records audio
 * and the daemon transcribes it with whisper. This service immediately
 * reports "no match" instead of pretending to listen, so a system that falls
 * back to it fails visibly rather than hanging.
 */
class AsunaRecognitionService : RecognitionService() {
    override fun onStartListening(intent: Intent?, listener: Callback?) {
        listener?.error(SpeechRecognizer.ERROR_NO_MATCH)
    }

    override fun onCancel(listener: Callback?) {
        listener?.error(SpeechRecognizer.ERROR_CLIENT)
    }

    override fun onStopListening(listener: Callback?) {
        listener?.error(SpeechRecognizer.ERROR_NO_MATCH)
    }
}
