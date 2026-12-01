package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

// A meeting on the phone is a folder shaped like an mt.py data folder (FORMAT.md section 2): the folder name
// (_data_path, mt.py:5813-5830), the export folder's hour and stem (hour_stamp mt.py:5903-5914, claim_stem
// mt.py:5946-5969), the name rule (check_name mt.py:425-435, and the phone's stricter one), and the files phone.json,
// transcript.json (mt.py:4138) and checkpoint/<a>-<b>.json.

object MeetingFiles {
    const val AUDIO = "audio.wav"
    const val TRANSCRIPT = "transcript.json"
    const val PHONE = "phone.json"
    const val CHECKPOINT = "checkpoint"

    /** The export folder's name (the Mac app's output folder layout, FORMAT.md section 3). */
    const val EXPORT_FOLDER = "Meeting Transcriber"
}

object MeetingFolder {
    private fun format(time: Instant, pattern: String, zone: ZoneId): String =
        DateTimeFormatter.ofPattern(pattern, Locale.ROOT).withZone(zone).format(time)

    /** The time stamp a data folder's name begins with: local time, ASCII digits. */
    fun stamp(time: Instant, zone: ZoneId = ZoneId.systemDefault()) = format(time, "uuuuMMdd-HHmmss", zone)

    /** _data_path (mt.py:5813-5830): `<stamp>-<name>`, `<stamp>` without a name; the n-th folder of that second is
     *  `-<name>-<n>`, or `-recording-<n>` without a name. */
    fun name(stamp: String, name: String?, number: Int = 1): String {
        var n = name ?: ""
        if (number > 1) n = n.ifEmpty { "recording" } + "-$number"
        return stamp + if (n.isEmpty()) "" else "-$n"
    }

    /** The stamp and the name of a data folder ("20261110-103728-weekly call" -> stamp, "weekly call"), as the Mac app
     *  reads it (Recordings.parse); null when it does not begin with a stamp. */
    fun parse(folderName: String): Pair<String, String>? {
        if (folderName.length < 15 || folderName[8] != '-') return null
        for (k in 0 until 15) if (k != 8 && folderName[k] !in '0'..'9') return null
        return Pair(folderName.substring(0, 15), folderName.substring(15).removePrefix("-"))
    }

    /** hour_stamp (mt.py:5903-5914): the export subfolder of a meeting, `yy-mm-dd hh`, from its data folder's name; null
     *  when the name has no valid stamp (mt.py then takes the current hour: [hourStamp] of now). */
    fun hourStamp(folderName: String): String? {
        val s = PyText.codePoints(folderName)
        if (s.size < 15 || s[8] != '-'.code) return null
        val d = IntArray(14)
        var n = 0
        for (k in 0 until 15) {
            if (k == 8) continue
            d[n++] = PyText.digit(s[k]) ?: return null
        }
        val year = d[0] * 1000 + d[1] * 100 + d[2] * 10 + d[3]
        val month = d[4] * 10 + d[5]
        val day = d[6] * 10 + d[7]
        val hour = d[8] * 10 + d[9]
        val minute = d[10] * 10 + d[11]
        val leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        val days = intArrayOf(31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)
        if (year < 1 || month !in 1..12 || day !in 1..days[month - 1] || hour >= 24 || minute >= 60) return null  // strptime refuses it
        return "${PyText.pad2((year % 100).toLong())}-${PyText.pad2(month.toLong())}-${PyText.pad2(day.toLong())} " +
            PyText.pad2(hour.toLong())
    }

    fun hourStamp(time: Instant, zone: ZoneId = ZoneId.systemDefault()) = format(time, "uu-MM-dd HH", zone)

    /** claim_stem (mt.py:5946-5969) for a meeting whose files are not yet in the export folder: [stem] when no file there
     *  is called `<stem>.*`, else `stem-2`, `stem-3` …. [existing]: the names of the files of other meetings in that hour
     *  folder. */
    fun claimStem(stem: String, existing: List<String>): String {
        fun taken(candidate: String) = existing.any { it.startsWith("$candidate.") }
        var candidate = stem
        var k = 1
        while (taken(candidate)) {
            k++
            candidate = "$stem-$k"
        }
        return candidate
    }

    /** The stem of a meeting's exported files: its name, or "recording" without one. */
    fun exportStem(folderName: String): String = parse(folderName)?.second?.ifEmpty { null } ?: "recording"

    /** The zip for the Mac app: `<yyyyMMdd-HHmmss>-<name>.zip`, holding the folder with audio.wav only. */
    fun zipName(folderName: String) = "$folderName.zip"

    /** An ISO 8601 time with the local offset ("2026-11-29T14:05:00+01:00"), as phone.json and speed.json write it. */
    fun timestamp(time: Instant, zone: ZoneId = ZoneId.systemDefault()) = format(time, "uuuu-MM-dd'T'HH:mm:ssxxx", zone)
}

/** The meeting name: it becomes a folder and file name on the phone, the Mac and Windows. */
object MeetingName {
    const val MAX_LENGTH = 64
    private val RESERVED = setOf("CON", "PRN", "AUX", "NUL") + (1..9).flatMap { listOf("COM$it", "LPT$it") }

    /** The name as typed, without white space at its ends. */
    fun clean(name: String) = PyText.strip(name)

    /** Why the phone does not take a (cleaned) name, or null. It holds letters (with their marks), digits, spaces, `-`
     *  and `_`, at most 64 characters (UTF-16, as Windows counts), and is no Windows device name: stricter than mt.py's
     *  own check, so every phone name is one mt.py and Windows accept. Empty: no name. */
    fun problem(name: String): String? {
        for (cp in PyText.codePoints(name)) {
            val ok = when (Character.getType(cp).toByte()) {
                Character.UPPERCASE_LETTER, Character.LOWERCASE_LETTER, Character.TITLECASE_LETTER, Character.MODIFIER_LETTER,
                Character.OTHER_LETTER, Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK,
                Character.ENCLOSING_MARK, Character.DECIMAL_DIGIT_NUMBER -> true
                else -> cp == ' '.code || cp == '-'.code || cp == '_'.code
            }
            if (!ok) return "A name can hold letters, digits, spaces, - and _ only."
        }
        if (name.length > MAX_LENGTH) return "A name can be at most $MAX_LENGTH characters long."
        if (name.uppercase(Locale.ROOT) in RESERVED) return "$name is a device name on Windows: choose another name."
        return null
    }

    /** check_name (mt.py:425-435) outside Windows: no `/`, `\`, `:` or NUL. */
    fun acceptedByMt(name: String) = name.none { it == '/' || it == '\\' || it == ':' || it == '\u0000' }
}

enum class MeetingState(val id: String) {
    RECORDING("recording"), UNFINISHED("unfinished"), TRANSCRIBING("transcribing"), DONE("done"), FAILED("failed");

    companion object {
        fun fromId(id: String?): MeetingState? = entries.firstOrNull { it.id == id }
    }
}

/** phone.json: the phone's own state of a meeting (mt.py and the Mac app ignore the file). */
data class PhoneState(
    val state: MeetingState,
    val created: String,
    val limitS: Double,
    val recordedS: Double = 0.0,
    /** The languages spoken (codes); empty: any, recognised per chunk (the default). */
    val spoken: List<String> = emptyList(),
    val granularity: String = "auto",
    /** Translation targets by their English names. */
    val translateTo: List<String> = emptyList(),
    val model: String? = null,
    val engine: String? = null,
    val live: Boolean = false,
    val pauses: List<Pause> = emptyList(),
    val mic: Mic? = null,
    val jobs: List<Job> = emptyList(),
    /** What happened during the recording, in header_notes form (`[hh:mm:ss] text` is placed at that time): the
     *  microphone changed, the app was closed. The pause notes come from [pauses]. */
    val notes: List<String> = emptyList(),
    val schema: Int = 1,
) {
    /** [reason] is a [PauseReason]'s text, or null when the user paused. */
    data class Pause(val atS: Double, val lengthS: Double, val reason: String? = null) {
        fun toJson(): Json = Json.obj("at_s" to Json.Num(atS), "length_s" to Json.Num(lengthS), "reason" to Json.of(reason))

        companion object {
            fun of(atS: Double, lengthS: Double, reason: PauseReason?) = Pause(atS, lengthS, reason?.text)
        }
    }

    /** [source] is "UNPROCESSED" or "VOICE_RECOGNITION" on Android, "measurement" on the iPhone. */
    data class Mic(val source: String, val voiceProcessing: Boolean, val route: String?) {
        fun toJson(): Json =
            Json.obj("source" to Json.Str(source), "voice_processing" to Json.Bool(voiceProcessing), "route" to Json.of(route))
    }

    data class Job(
        val started: String,
        val model: String,
        val audioS: Double,
        val procS: Double,
        val thermalMax: String?,
        val rtf: Double? = if (audioS > 0) procS / audioS else null,
    ) {
        fun toJson(): Json = Json.obj(
            "started" to Json.Str(started), "model" to Json.Str(model), "audio_s" to Json.Num(audioS),
            "proc_s" to Json.Num(procS), "rtf" to Json.of(rtf), "thermal_max" to Json.of(thermalMax),
        )
    }

    fun toJson(): Json = Json.obj(
        "schema" to Json.of(schema), "state" to Json.Str(state.id), "created" to Json.Str(created),
        "recorded_s" to Json.Num(recordedS), "limit_s" to Json.Num(limitS), "spoken" to Json.of(spoken),
        "granularity" to Json.Str(granularity), "translate_to" to Json.of(translateTo), "model" to Json.of(model),
        "engine" to Json.of(engine), "live" to Json.Bool(live), "pauses" to Json.Arr(pauses.map { it.toJson() }),
        "mic" to (mic?.toJson() ?: Json.Null), "jobs" to Json.Arr(jobs.map { it.toJson() }), "notes" to Json.of(notes),
    )

    companion object {
        /** Missing keys take their defaults, so a file of an older build still reads. */
        fun fromJson(v: Json): PhoneState = PhoneState(
            schema = v["schema"].int ?: 1,
            state = MeetingState.fromId(v["state"].string) ?: throw IOException("phone.json: unknown state ${v["state"]}"),
            created = v["created"].string ?: "",
            recordedS = v["recorded_s"].double ?: 0.0,
            limitS = v["limit_s"].double ?: 14400.0,
            spoken = v["spoken"].strings,
            granularity = v["granularity"].string ?: "auto",
            translateTo = v["translate_to"].strings,
            model = v["model"].string,
            engine = v["engine"].string,
            live = v["live"].bool ?: false,
            pauses = v["pauses"].array.map { Pause(it["at_s"].double ?: 0.0, it["length_s"].double ?: 0.0, it["reason"].string) },
            mic = v["mic"].takeUnless { it.isNull }?.let {
                Mic(it["source"].string ?: "", it["voice_processing"].bool ?: false, it["route"].string)
            },
            jobs = v["jobs"].array.map {
                Job(it["started"].string ?: "", it["model"].string ?: "", it["audio_s"].double ?: 0.0,
                    it["proc_s"].double ?: 0.0, it["thermal_max"].string, it["rtf"].double)
            },
            notes = v["notes"].strings,
        )

        fun parse(text: String) = fromJson(Json.parse(text))
    }
}

/** transcript.json as mt.py writes it (mt.py:4138): written only when the transcription is complete. `translations` is
 *  always {} on the phone (the translations are in the .txt files). */
data class TranscriptDocument(val source: String, val whisper: String, val lines: List<TranscriptLine>) {
    fun toJson(): Json = Json.obj(
        "source" to Json.Str(source), "whisper" to Json.Str(whisper), "lines" to Json.Arr(lines.map { it.toJson() }),
        "translations" to Json.Obj(emptyMap()),
    )

    companion object {
        /** "phone:<device>:audio.wav". */
        fun phoneSource(device: String) = "phone:$device:${MeetingFiles.AUDIO}"

        fun parse(text: String): TranscriptDocument {
            val v = Json.parse(text)
            val lines = v["lines"] as? Json.Arr ?: throw IOException("transcript.json has no lines")
            return TranscriptDocument(v["source"].string ?: "", v["whisper"].string ?: "", lines.items.map(TranscriptLine::fromJson))
        }
    }
}

/** One finished chunk of a transcription that is not complete: checkpoint/<a>-<b>.json, the lines of samples a..b
 *  (made-up lines kept with their mark, they are counted at the end) and the model they were decoded with. */
data class ChunkCheckpoint(val a: Long, val b: Long, val model: String, val lines: List<TranscriptLine>) {
    val fileName: String get() = "$a-$b.json"

    fun toJson(): Json = Json.obj(
        "a" to Json.of(a), "b" to Json.of(b), "model" to Json.Str(model), "lines" to Json.Arr(lines.map { it.toJson() }),
    )

    companion object {
        /** The samples a file name stands for ("16000-480000.json"), or null. */
        fun span(fileName: String): SampleSpan? {
            if (!fileName.endsWith(".json")) return null
            val parts = fileName.removeSuffix(".json").split("-")
            if (parts.size != 2 || parts.any { p -> p.isEmpty() || !p.all { it in '0'..'9' } }) return null
            val a = parts[0].toLongOrNull() ?: return null
            val b = parts[1].toLongOrNull() ?: return null
            return if (b >= a) SampleSpan(a, b) else null
        }

        fun parse(text: String): ChunkCheckpoint {
            val v = Json.parse(text)
            return ChunkCheckpoint(
                v["a"].long ?: throw IOException("checkpoint without a"), v["b"].long ?: throw IOException("checkpoint without b"),
                v["model"].string ?: "", v["lines"].array.map(TranscriptLine::fromJson),
            )
        }
    }
}

/** The phone's data folder, `<app storage>/data`, and the files of its meetings. */
class MeetingStore(val data: File) {
    /** Makes a new meeting folder (the data folder too, if missing); another folder of that second and name gives `-2`,
     *  `-3` … as mt.py's _new_dir and the Mac app's DataFolder.make do. */
    fun makeFolder(name: String?, time: Instant = Instant.now(), zone: ZoneId = ZoneId.systemDefault()): File {
        Files.createDirectories(data.toPath())
        val stamp = MeetingFolder.stamp(time, zone)
        for (number in 1..999) {
            val folder = File(data, MeetingFolder.name(stamp, name, number))
            try {
                Files.createDirectory(folder.toPath())
                return folder
            } catch (_: FileAlreadyExistsException) {
                continue                                        // taken: the next number
            }
        }
        throw IOException("999 meetings in one second: ${MeetingFolder.name(stamp, name)}")
    }

    /** The meeting folders, newest first (by the stamp of their names). */
    fun folders(): List<File> {
        val names = data.list()?.filter { MeetingFolder.parse(it) != null && File(data, it).isDirectory } ?: return emptyList()
        return names.sortedWith(compareByDescending<String> { MeetingFolder.parse(it)!!.first }.thenByDescending { it })
            .map { File(data, it) }
    }

    fun readPhone(folder: File): PhoneState = PhoneState.parse(File(folder, MeetingFiles.PHONE).readText(Charsets.UTF_8))

    /** Written whole or not at all. */
    fun writePhone(state: PhoneState, folder: File) = writeAtomically(File(folder, MeetingFiles.PHONE), state.toJson().write())

    fun readTranscript(folder: File): TranscriptDocument =
        TranscriptDocument.parse(File(folder, MeetingFiles.TRANSCRIPT).readText(Charsets.UTF_8))

    /** Written whole or not at all; its presence marks the transcription complete. */
    fun writeTranscript(document: TranscriptDocument, folder: File) =
        writeAtomically(File(folder, MeetingFiles.TRANSCRIPT), document.toJson().write())

    fun hasTranscript(folder: File) = File(folder, MeetingFiles.TRANSCRIPT).isFile

    fun writeCheckpoint(checkpoint: ChunkCheckpoint, folder: File) {
        val dir = File(folder, MeetingFiles.CHECKPOINT)
        Files.createDirectories(dir.toPath())
        writeAtomically(File(dir, checkpoint.fileName), checkpoint.toJson().write())
    }

    /** The finished chunks of an unfinished transcription made with [model], by start; chunks of another model, and
     *  files that do not read, are left out (a transcription with another model starts from the beginning). */
    fun checkpoints(folder: File, model: String): List<ChunkCheckpoint> {
        val dir = File(folder, MeetingFiles.CHECKPOINT)
        val names = dir.list() ?: return emptyList()
        return names.mapNotNull { name ->
            val span = ChunkCheckpoint.span(name) ?: return@mapNotNull null
            val checkpoint = try {
                ChunkCheckpoint.parse(File(dir, name).readText(Charsets.UTF_8))
            } catch (_: IOException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
            checkpoint?.takeIf { it.model == model && it.a == span.start && it.b == span.end }
        }.sortedBy { it.a }
    }

    fun removeCheckpoints(folder: File) {
        val dir = File(folder, MeetingFiles.CHECKPOINT)
        if (dir.exists() && !dir.deleteRecursively()) throw IOException("cannot remove $dir")
    }

    /** At start-up: every meeting whose phone.json still says `recording` was cut short (the app was closed). Its
     *  audio.wav gets the sizes from its length ([WavHeader.repair]). Returns those folders with the seconds of audio
     *  they hold; the app then writes their notes and state. */
    fun repairInterrupted(): List<Pair<File, Double>> = folders().mapNotNull { folder ->
        val state = try {
            readPhone(folder)
        } catch (_: IOException) {
            null
        } catch (_: IllegalArgumentException) {
            null
        }
        if (state?.state != MeetingState.RECORDING) return@mapNotNull null
        val audio = File(folder, MeetingFiles.AUDIO)
        if (!audio.isFile) return@mapNotNull null
        val bytes = try {
            WavHeader.repair(audio)
        } catch (_: IOException) {
            return@mapNotNull null
        }
        Pair(folder, WavHeader.seconds(bytes))
    }

    companion object {
        /** Writes UTF-8 text to a temporary file beside [file], flushes it to the disk and renames it over [file]. */
        fun writeAtomically(file: File, text: String) {
            val tmp = File(file.parentFile, ".${file.name}.tmp")
            FileOutputStream(tmp).use {
                it.write(text.toByteArray(Charsets.UTF_8))
                it.fd.sync()
            }
            try {
                Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
        }
    }
}
