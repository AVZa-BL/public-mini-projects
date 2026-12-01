package com.github.avza_bl.meetingtranscriber.work

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.Notifications

/**
 * The job service (spec 3.3): a foreground service of type mediaProcessing on Android 15 and later (6 h in 24 h; when
 * the system's time is up, onTimeout stops the service at once and the job at its next check, and the meeting stays
 * unfinished, with its checkpoint), dataSync below. It runs the queued jobs one after the other on its own thread and
 * stops when none is left.
 */
class TranscribeService : Service() {
    // Main thread only.
    private var worker: Thread? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var lastStartId = 0
    private val main = Handler(Looper.getMainLooper())

    /** Set by onTimeout: the worker takes no other job, and this service is already stopped. */
    @Volatile
    private var stopping = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStartId = startId
        foreground = this
        val type = if (Build.VERSION.SDK_INT >= 35) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
                   else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        ServiceCompat.startForeground(this, Notifications.JOB_ID, Notifications.jobNotification(this, AppModel.job.value), type)
        if (worker == null && !stopping) startWorker()
        return START_NOT_STICKY
    }

    private fun startWorker() {
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MeetingTranscriber:job")
                ?.apply { acquire(12 * 3600 * 1000L) }
        }
        worker = Thread({ loop() }, "jobs").apply { start() }
    }

    private fun loop() {
        try {
            while (!stopping) {
                val job = AppModel.nextJob() ?: break
                AppModel.run(job)
            }
        } catch (e: Throwable) {
            Log.e(TAG, "the job loop failed", e)              // an uncaught error here would end the whole app
        } finally {
            main.post { finished() }
        }
    }

    /**
     * The worker has ended (main thread). A job queued meanwhile gets a new worker. Otherwise the service stops with
     * the last start id it was given: when a newer start (kick) has reached the system, stopSelfResult does nothing and
     * that start's onStartCommand starts a worker, so the service is never stopped while it still owes startForeground.
     */
    private fun finished() {
        worker = null
        if (stopping) {
            // A progress notice the worker posted just before onTimeout's cancel may have outlived stopForeground.
            // A newer service shows its own notice under the same id: that one is left alone.
            if (foreground == null) NotificationManagerCompat.from(this).cancel(Notifications.JOB_ID)
            return
        }
        if (AppModel.canRunJob()) {
            startWorker()
            return
        }
        releaseWakeLock()
        if (stopSelfResult(lastStartId) && foreground === this) foreground = null
    }

    /**
     * Android 15 and later: the mediaProcessing (or dataSync) time is used up. The service has a few seconds to stop
     * (developer.android.com/develop/background-work/services/fgs/timeout), so it stops now; the job stops at its next
     * check (between chunks, or within the decode through the engine's abort), and the meeting can be continued later.
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopping = true
        if (foreground === this) foreground = null
        AppModel.jobCancel?.cancel("the system's time limit for background work")
        AppModel.queue.value = emptyList()
        AppModel.message.value = "Android stopped the transcription (its daily limit for background work). Open the " +
            "meeting and press Continue: the finished part is kept."
        releaseWakeLock()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    override fun onDestroy() {
        releaseWakeLock()
        if (foreground === this) foreground = null
        super.onDestroy()
    }

    private companion object {
        const val TAG = "TranscribeService"

        /** The instance that is in the foreground now (main thread only). */
        var foreground: TranscribeService? = null
    }
}
