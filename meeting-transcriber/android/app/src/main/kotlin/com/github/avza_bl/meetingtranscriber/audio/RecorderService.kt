package com.github.avza_bl.meetingtranscriber.audio

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.Notifications
import java.io.File

/**
 * The recording's foreground service, of type microphone (spec 3.3). It is started from the visible record screen (a
 * microphone service cannot be created in the background), holds a partial wake lock so the recording goes on with
 * the screen off, and shows the ongoing notification with Pause and Stop. It is not restarted by the system after it
 * was killed: the next start repairs the file instead (AppModel.repairAtStart).
 */
class RecorderService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> start(File(intent.getStringExtra(EXTRA_FOLDER) ?: return stopNow()))
            ACTION_PAUSE -> AppModel.pauseRecording()
            ACTION_RESUME -> AppModel.resumeRecording()
            ACTION_EXTEND -> AppModel.extendRecording()
            ACTION_STOP -> AppModel.stopRecording()
            else -> if (AppModel.session == null) return stopNow()
        }
        return START_NOT_STICKY
    }

    private fun stopNow(): Int {
        stopSelf()
        return START_NOT_STICKY
    }

    private fun start(folder: File) {
        val type = if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
        ServiceCompat.startForeground(this, Notifications.RECORDING_ID, Notifications.recording(this, null, true), type)
        wakeLock = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MeetingTranscriber:recording")
            ?.apply { acquire(9 * 3600 * 1000L) }
        val session = AppModel.beginSession(folder)
        if (session == null) {
            stopSelf()
            return
        }
        instance = this
        Thread({
            session.join()
            release()
        }, "recorder-wait").start()
    }

    private fun release() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        instance = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }

    companion object {
        const val ACTION_START = "com.github.avza_bl.meetingtranscriber.record.START"
        const val ACTION_PAUSE = "com.github.avza_bl.meetingtranscriber.record.PAUSE"
        const val ACTION_RESUME = "com.github.avza_bl.meetingtranscriber.record.RESUME"
        const val ACTION_EXTEND = "com.github.avza_bl.meetingtranscriber.record.EXTEND"
        const val ACTION_STOP = "com.github.avza_bl.meetingtranscriber.record.STOP"
        const val EXTRA_FOLDER = "folder"

        @Volatile
        private var instance: RecorderService? = null
        private var lastUpdate = 0L
        private var lastPaused: Boolean? = null

        /** The notification follows the recording: every 5 s, and at once when it pauses or resumes. */
        fun update(context: Context, snapshot: RecordingSnapshot) {
            if (instance == null || snapshot.ended) return
            val now = System.currentTimeMillis()
            if (now - lastUpdate < 5000 && lastPaused == snapshot.paused) return
            lastUpdate = now
            lastPaused = snapshot.paused
            val canExtend = AppModel.session?.canExtend ?: false
            Notifications.post(context, Notifications.RECORDING_ID, Notifications.recording(context, snapshot, canExtend))
        }
    }
}
