package dev.thedreamdev.asuna.tile

import android.app.PendingIntent
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import dev.thedreamdev.asuna.MainActivity
import dev.thedreamdev.asuna.R
import dev.thedreamdev.asuna.assistant.AssistantBridge

/**
 * The quick-settings tile: one tap opens the assistant quick sheet.
 *
 * It is a launcher shortcut, not a toggle - the tile is stateless and always
 * inactive - so it never claims to be "on" for a sheet that was dismissed.
 * On Android 14+ the system requires the collapse-safe PendingIntent overload.
 */
class AsunaTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            label = "Asuna"
            state = Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra(AssistantBridge.EXTRA_LAUNCH_KIND, AssistantBridge.KIND_QUICK_SHEET)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pending = PendingIntent.getActivity(
                this,
                0,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            startActivityAndCollapse(pending)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}
