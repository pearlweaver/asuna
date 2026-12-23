package dev.thedreamdev.asuna.assistant

import android.service.voice.VoiceInteractionService

/**
 * Makes Asuna selectable as the device's assistant.
 *
 * The service itself has no interactive UI: a Home long-press starts
 * [AsunaVoiceInteractionSessionService], whose session opens the Flutter
 * quick sheet in [dev.thedreamdev.asuna.MainActivity]. The role is requested
 * from the app (RoleManager.ROLE_ASSISTANT) with the system assistant
 * settings as the fallback on builds without the role.
 */
class AsunaVoiceInteractionService : VoiceInteractionService()
