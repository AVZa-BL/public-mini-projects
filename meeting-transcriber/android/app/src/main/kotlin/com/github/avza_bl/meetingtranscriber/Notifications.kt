package com.github.avza_bl.meetingtranscriber

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.github.avza_bl.meetingtranscriber.audio.RecorderService
import com.github.avza_bl.meetingtranscriber.audio.RecordingSnapshot
import java.io.File

/** The app's notifications: the ongoing recording (with Pause and Stop), a job's progress, the limit notice. */
object Notifications {
    const val RECORDING_CHANNEL = "recording"
    const val JOBS_CHANNEL = "jobs"
    const val NOTICES_CHANNEL = "notices"

    const val RECORDING_ID = 1
    const val JOB_ID = 2
    const val NOTICE_ID = 3

    fun createChannels(context: Context) {
        val nm = context.getSystemService(NotificationManager::class.java) ?: return
        nm.createNotificationChannel(
            NotificationChannel(RECORDING_CHANNEL, "Recording", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Shown while a meeting is recorded"
                setShowBadge(false)
            },
        )
        nm.createNotificationChannel(
            NotificationChannel(JOBS_CHANNEL, "Transcription", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Progress of a transcription or translation"
                setShowBadge(false)
            },
        )
        nm.createNotificationChannel(
            NotificationChannel(NOTICES_CHANNEL, "Notices", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "A recording near its limit"
            },
        )
    }

    private fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
        context, 0, Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    private fun action(context: Context, action: String, code: Int): PendingIntent = PendingIntent.getService(
        context, code, Intent(context, RecorderService::class.java).setAction(action),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    fun recording(context: Context, snapshot: RecordingSnapshot?, canExtend: Boolean): Notification {
        val title = snapshot?.let { "Recording ${Texts.meetingTitle(it.folder.name)}" } ?: "Recording"
        val text = snapshot?.let { Texts.recordingText(it.recordedS, it.limitS, it.paused, it.interrupted?.text) } ?: "Starting"
        val b = NotificationCompat.Builder(context, RECORDING_CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openApp(context))
        if (snapshot != null && !snapshot.ended) {
            if (snapshot.paused && snapshot.interrupted == null) {
                b.addAction(0, "Resume", action(context, RecorderService.ACTION_RESUME, 1))
            } else if (!snapshot.paused) {
                b.addAction(0, "Pause", action(context, RecorderService.ACTION_PAUSE, 2))
            }
            b.addAction(0, "Stop", action(context, RecorderService.ACTION_STOP, 3))
            if (canExtend && snapshot.limitS - snapshot.recordedS <= 600) {
                b.addAction(0, "Extend +1 h", action(context, RecorderService.ACTION_EXTEND, 4))
            }
        }
        return b.build()
    }

    fun jobNotification(context: Context, ui: JobUi?): Notification {
        val b = NotificationCompat.Builder(context, JOBS_CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(ui?.let { "${it.phase.removeSuffix(":")} ${it.title}" } ?: "Meeting Transcriber")
            .setContentText(ui?.text ?: "Starting")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setContentIntent(openApp(context))
        val f = ui?.fraction
        if (f != null) b.setProgress(1000, (f * 1000).toInt(), false) else b.setProgress(0, 0, true)
        return b.build()
    }

    private var lastJobUpdate = 0L

    /** Updates the job notification, at most twice a second. */
    fun job(context: Context, ui: JobUi) {
        val now = System.currentTimeMillis()
        if (now - lastJobUpdate < 500) return
        lastJobUpdate = now
        post(context, JOB_ID, jobNotification(context, ui))
    }

    /** 10 minutes before a recording's limit (spec 2.4): a notice with "Extend +1 h". */
    fun nearLimit(context: Context, folder: File) {
        val n = NotificationCompat.Builder(context, NOTICES_CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("The recording stops in 10 minutes")
            .setContentText("${Texts.meetingTitle(folder.name)} reaches its limit. Extend it by an hour?")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(openApp(context))
            .addAction(0, "Extend +1 h", action(context, RecorderService.ACTION_EXTEND, 5))
            .build()
        post(context, NOTICE_ID, n)
    }

    fun post(context: Context, id: Int, notification: Notification) {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return
        NotificationManagerCompat.from(context).notify(id, notification)
    }

    fun cancel(context: Context, id: Int) = NotificationManagerCompat.from(context).cancel(id)
}
