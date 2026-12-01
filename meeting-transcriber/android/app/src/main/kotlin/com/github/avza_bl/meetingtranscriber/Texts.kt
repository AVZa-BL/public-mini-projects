package com.github.avza_bl.meetingtranscriber

import com.github.avza_bl.meetingtranscriber.core.MeetingFolder
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.Transcript
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.roundToInt

/** The texts of the notifications and screens that hold numbers. No Android classes: the JVM tests check them. */
object Texts {
    /** A meeting's name for people: its name, or "Recording" when it has none. */
    fun meetingTitle(folderName: String): String =
        MeetingFolder.parse(folderName)?.second?.ifEmpty { null } ?: "Recording"

    /** "0:05:07" below 10 h, as the record screen's timer. */
    fun clock(seconds: Double): String {
        val s = seconds.toLong().coerceAtLeast(0)
        return "%d:%02d:%02d".format(Locale.ROOT, s / 3600, s % 3600 / 60, s % 60)
    }

    /** "about 3 min left", "less than a minute left", "about 1 h 20 min left". */
    fun eta(seconds: Double?): String? {
        if (seconds == null || !seconds.isFinite() || seconds < 0) return null
        if (seconds < 60) return "less than a minute left"
        val minutes = ceil(seconds / 60).toLong()
        return if (minutes < 60) "about $minutes min left" else "about ${minutes / 60} h ${minutes % 60} min left"
    }

    fun percent(fraction: Double): String = "${(fraction.coerceIn(0.0, 1.0) * 100).toInt()} %"

    /** The recording notification: "Recorded 0:12:34 of 4 h" / "Paused at 0:12:34" / "Paused by a call at 0:12:34". */
    fun recordingText(recordedS: Double, limitS: Double, paused: Boolean, reason: String?): String = when {
        reason != null -> "Paused (${reason}) at ${clock(recordedS)}"
        paused -> "Paused at ${clock(recordedS)}"
        else -> "Recorded ${clock(recordedS)} of ${limitHours(limitS)}"
    }

    fun limitHours(limitS: Double): String {
        val h = limitS / 3600
        return if (h == Math.floor(h)) "${h.toLong()} h" else "%.1f h".format(Locale.ROOT, h)
    }

    /** The job notification and banner: "Transcribing weekly: 42 %, about 3 min left". */
    fun jobText(title: String, phase: String, fraction: Double?, etaS: Double?): String {
        val parts = ArrayList<String>()
        fraction?.let { parts.add(percent(it)) }
        eta(etaS)?.let { parts.add(it) }
        return "$phase $title" + if (parts.isEmpty()) "" else ": " + parts.joinToString(", ")
    }

    /** "0.19 × real time (live 0.23)". */
    fun rtf(rtf: Double?, live: Double?): String {
        if (rtf == null) return "not measured"
        val main = "%.2f × real time".format(Locale.ROOT, rtf)
        return if (live == null) main else main + " (live %.2f)".format(Locale.ROOT, live)
    }

    /** "60 MB", "1.2 GB". */
    fun size(bytes: Long): String = when {
        bytes >= 1_000_000_000 -> "%.1f GB".format(Locale.ROOT, bytes / 1e9)
        bytes >= 1_000_000 -> "${(bytes / 1e6).roundToInt()} MB"
        else -> "${(bytes / 1e3).roundToInt()} KB"
    }

    /** The meetings list's state: "Recording", "Unfinished", "Transcribing 42 %", "Done", "Failed". */
    fun state(state: MeetingState, fraction: Double?): String = when (state) {
        MeetingState.RECORDING -> "Recording"
        MeetingState.UNFINISHED -> "Unfinished"
        MeetingState.TRANSCRIBING -> "Transcribing" + (fraction?.let { " " + percent(it) } ?: "")
        MeetingState.DONE -> "Done"
        MeetingState.FAILED -> "Failed"
    }

    /** What a delete removes, for the confirmation. */
    fun deleteText(title: String, lengthS: Double, translations: Int): String {
        val what = buildList {
            add("its recording (${clock(lengthS)})")
            add("its transcript")
            if (translations > 0) add("$translations translation${if (translations == 1) "" else "s"}")
        }
        return "Delete “$title”? This deletes ${what.joinToString(", ")} from this phone. Files you shared stay where you sent them."
    }

    /** A transcript line as the screens show it: the file's own format. */
    fun line(line: com.github.avza_bl.meetingtranscriber.core.TranscriptLine): String = Transcript.format(line)
}
