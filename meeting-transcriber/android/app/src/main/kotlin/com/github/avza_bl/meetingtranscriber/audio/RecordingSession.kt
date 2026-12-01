package com.github.avza_bl.meetingtranscriber.audio

import android.content.Context
import android.media.AudioManager
import android.os.StatFs
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.MeetingStore
import com.github.avza_bl.meetingtranscriber.core.PauseReason
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.WavHeader
import com.github.avza_bl.meetingtranscriber.engine.monotonicSeconds
import java.io.File
import kotlin.math.sqrt

/** What the record screen and the notification show. */
data class RecordingSnapshot(
    val folder: File,
    val recordedS: Double,
    val limitS: Double,
    /** 0..1, a speaking voice about 0.25 (mt.py's LEVEL). */
    val level: Float,
    val paused: Boolean,
    /** Paused by a call or another app (not by the user). */
    val interrupted: PauseReason?,
    val ended: Boolean = false,
)

/** How a recording ended. */
enum class RecordingEnd { STOPPED, LIMIT, STORAGE, FAILED }

/**
 * One recording (spec 2.4 and 3.3, as mt.py's record): the microphone's samples go into audio.wav, whose header is
 * rewritten and flushed every 5 s. Pause, an interruption (the system silences the stream for a call or another app,
 * or the stream fails) and the limit work as in mt.py: recorded time stops while paused, and each pause becomes a
 * pause note at its recorded time. The limit is 4 h by default and at most 8 h; 10 minutes before it there is a notice;
 * "Extend" adds an hour. Below 300 MB of free space the recording stops with a note. The controls may be called from
 * any thread; the loop runs on its own thread.
 */
class RecordingSession(
    private val context: Context,
    val folder: File,
    private val store: MeetingStore,
    initial: PhoneState,
    private val listener: Listener,
    private val clock: () -> Double = ::monotonicSeconds,
) {
    interface Listener {
        fun onSnapshot(snapshot: RecordingSnapshot)

        /** 10 minutes before the limit. */
        fun onNearLimit(session: RecordingSession)

        /** The microphone is open and samples are being written: the live worker may start. */
        fun onStarted(session: RecordingSession)

        fun onEnded(session: RecordingSession, end: RecordingEnd, error: Throwable?)
    }

    private val lock = Any()
    private var phone = initial
    private val pauses = ArrayList<PhoneState.Pause>(initial.pauses)
    private val notes = ArrayList<String>(initial.notes)

    @Volatile
    var limitS: Double = initial.limitS
        private set

    @Volatile
    private var userPaused = false

    @Volatile
    private var stopRequested = false

    @Volatile
    private var extendRequests = 0

    @Volatile
    var samplesWritten: Long = 0
        private set

    private var thread: Thread? = null
    val audioFile: File get() = File(folder, MeetingFiles.AUDIO)
    val recordedS: Double get() = samplesWritten.toDouble() / Microphone.RATE
    val paused: Boolean get() = userPaused

    fun start() {
        thread = Thread({ run() }, "recorder").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    fun pause() {
        userPaused = true
    }

    fun resume() {
        userPaused = false
    }

    /** An hour more, up to 8 h. */
    fun extend() {
        extendRequests++
    }

    fun stop() {
        stopRequested = true
    }

    fun join() = thread?.join()

    val canExtend: Boolean get() = limitS + EXTEND_S <= MAX_S

    private fun run() {
        var end = RecordingEnd.STOPPED
        var error: Throwable? = null
        var mic: Microphone? = null
        var writer: WavWriter? = null
        // An open pause: its recorded time, when it began and why (null: the user paused).
        var openAt = 0.0
        var openSince = 0.0
        var openReason: PauseReason? = null
        var open = false
        try {
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
            mic = Microphone.open(context)
            writer = WavWriter(audioFile, 5.0, clock)
            var route = mic.route
            synchronized(lock) {
                phone = phone.copy(mic = PhoneState.Mic(mic.sourceName, mic.voiceProcessing, route))
                save(MeetingState.RECORDING, 0.0)
            }
            listener.onStarted(this)
            var lastSnapshot = 0.0
            var lastRouteCheck = clock()
            var lastSpaceCheck = clock()
            var lastSilenceCheck = 0.0
            var silenced = false
            var zeroRun = 0L
            var failedSince = -1.0
            var noticed = false
            val am = context.getSystemService(AudioManager::class.java)
            while (!stopRequested) {
                val block = mic?.read()
                val now = clock()
                var failed = false
                if (block == null) {
                    // The stream broke (another app took the device, the audio server restarted): reopen it once a
                    // second; the time in between is an interruption.
                    failed = true
                    if (failedSince < 0) failedSince = now
                    mic?.close()
                    mic = null
                    Thread.sleep(1000)
                    mic = try {
                        Microphone.open(context)
                    } catch (e: Exception) {
                        null
                    }
                } else {
                    failedSince = -1.0
                }
                if (mic != null && now - lastSilenceCheck >= 0.5) {
                    silenced = mic.silenced
                    lastSilenceCheck = now
                }
                if (block != null) {
                    zeroRun = if (block.all { it.toInt() == 0 }) zeroRun + block.size else 0
                }
                // Two seconds of digital zero: the system gave the stream silence without saying so.
                val interrupted = failed || silenced || zeroRun >= 2L * Microphone.RATE
                val gate = userPaused || interrupted
                if (gate && !open) {
                    open = true
                    openAt = writer.seconds
                    openSince = now
                    openReason = if (userPaused) null else reason(am)
                } else if (!gate && open) {
                    open = false
                    synchronized(lock) { pauses.add(PhoneState.Pause.of(openAt, now - openSince, openReason)) }
                }
                var level = 0f
                if (!gate && block != null && block.isNotEmpty()) {
                    writer.write(block)
                    samplesWritten = writer.samples
                    var sq = 0.0
                    for (s in block) sq += (s / 32768.0) * (s / 32768.0)
                    level = minOf(1.0, sqrt(sq / block.size) * 4).toFloat()
                }
                // Extend, the notice and the limit (mt.py:1222-1239).
                if (extendRequests > 0) {
                    val n = extendRequests
                    extendRequests = 0
                    val grown = minOf(MAX_S, limitS + EXTEND_S * n)
                    if (grown > limitS) {
                        limitS = grown
                        noticed = false
                        synchronized(lock) {
                            notes.add("Recording extended: it now stops after ${limitText(limitS)}")
                            phone = phone.copy(limitS = limitS)
                        }
                    }
                }
                if (!noticed && limitS > NOTICE_S && writer.seconds >= limitS - NOTICE_S) {
                    noticed = true
                    synchronized(lock) { notes.add("The recording stops in 10 minutes (${limitText(limitS)} limit)") }
                    listener.onNearLimit(this)
                }
                if (writer.seconds >= limitS) {
                    synchronized(lock) { notes.add("Recording stopped at the ${limitText(limitS)} limit") }
                    end = RecordingEnd.LIMIT
                    break
                }
                if (now - lastSpaceCheck >= 60) {
                    lastSpaceCheck = now
                    if (freeBytes() < STOP_FREE_BYTES) {
                        synchronized(lock) {
                            notes.add("[${Transcript.hms(writer.seconds)}] The recording stopped here: the phone's storage is almost full")
                        }
                        end = RecordingEnd.STORAGE
                        break
                    }
                }
                if (mic != null && now - lastRouteCheck >= 1) {
                    lastRouteCheck = now
                    val r = mic.route
                    if (r != route) {
                        route = r
                        synchronized(lock) { notes.add("[${Transcript.hms(writer.seconds)}] The microphone changed to $r") }
                    }
                }
                if (now - lastSnapshot >= 0.1) {
                    lastSnapshot = now
                    listener.onSnapshot(
                        RecordingSnapshot(folder, writer.seconds, limitS, level, gate, if (interrupted && !userPaused) openReason else null),
                    )
                }
            }
            if (open) synchronized(lock) { pauses.add(PhoneState.Pause.of(openAt, clock() - openSince, openReason)) }
        } catch (e: InterruptedException) {
            end = RecordingEnd.STOPPED
        } catch (e: Throwable) {
            end = RecordingEnd.FAILED
            error = e
        } finally {
            try {
                writer?.close()
            } catch (e: Exception) {
                if (error == null) error = e
            }
            mic?.close()
            try {
                synchronized(lock) {
                    // A recording with no sound at all (the microphone never opened) is still a meeting: it says so.
                    save(if (writer == null) MeetingState.FAILED else MeetingState.UNFINISHED, writer?.seconds ?: 0.0)
                }
            } catch (e: Exception) {
                // phone.json could not be written (the storage is full): it keeps the last state written, and the
                // recording still ends (onEnded) instead of the uncaught error ending the app.
                if (error == null) error = e
            }
            listener.onSnapshot(RecordingSnapshot(folder, writer?.seconds ?: 0.0, limitS, 0f, false, null, ended = true))
            listener.onEnded(this, end, error)
        }
    }

    /** Why the system silenced the stream: a call (the phone's audio mode) or another app. */
    private fun reason(am: AudioManager?): PauseReason {
        val mode = am?.mode ?: AudioManager.MODE_NORMAL
        return if (mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_IN_COMMUNICATION ||
            mode == AudioManager.MODE_CALL_SCREENING || mode == MODE_CALL_REDIRECT || mode == MODE_COMMUNICATION_REDIRECT
        ) PauseReason.PHONE_CALL else PauseReason.OTHER_APP
    }

    private fun save(state: MeetingState, recordedS: Double) {
        phone = phone.copy(state = state, recordedS = recordedS, limitS = limitS, pauses = pauses.toList(), notes = notes.toList())
        store.writePhone(phone, folder)
    }

    private fun freeBytes(): Long = runCatching { StatFs(folder.path).availableBytes }.getOrDefault(Long.MAX_VALUE)

    companion object {
        const val EXTEND_S = 3600.0
        const val NOTICE_S = 600.0
        const val MAX_S = 8 * 3600.0
        const val DEFAULT_S = 4 * 3600.0

        /** Below this much free space a recording stops (spec 2.4). */
        const val STOP_FREE_BYTES = 300_000_000L

        /** A recording starts only with room for its limit plus this much (spec 2.4). */
        const val START_MARGIN_BYTES = 500_000_000L

        /** AudioManager.MODE_CALL_REDIRECT (API 31) and MODE_COMMUNICATION_REDIRECT (API 33), by value. */
        private const val MODE_CALL_REDIRECT = 5
        private const val MODE_COMMUNICATION_REDIRECT = 6

        /** _limit_text (mt.py:956-957): "4 h", or "90 min" for a limit that is not whole hours. */
        fun limitText(seconds: Double): String {
            fun g(x: Double) = if (x == Math.floor(x)) x.toLong().toString() else x.toString()
            return if (seconds % 3600 == 0.0) "${g(seconds / 3600)} h" else "${g(seconds / 60)} min"
        }

        /** Bytes a recording of [limitS] needs before it starts: 115.2 MB an hour, plus 500 MB. */
        fun bytesNeeded(limitS: Double): Long = (limitS * WavHeader.BYTES_PER_SECOND).toLong() + START_MARGIN_BYTES
    }
}
