package com.github.avza_bl.meetingtranscriber.core

// The transcript text of mt.py, byte for byte: fmt, parse_transcript and render (mt.py:5614-5665), the notes mt.py
// writes (pause_note mt.py:974-978, made_up_note mt.py:4001-4003, header_notes mt.py:4090-4102, the chunk notes of
// decode_chunk and transcribe_lines mt.py:2253, 2297-2305, 4076, 4086), decoded segments to lines (segment_lines
// mt.py:4006-4022), in_time_order (mt.py:4116-4118) and translation file names (translation_file_name mt.py:5708-5711).
// The contract is shared/FORMAT.md; the test vectors are shared/core_vectors.json.

/**
 * One line of a transcript: speech ([text] set) or a note ([note] set), as the dicts of mt.py's transcript.json.
 * [logprob], [temperature] and [compression] are what the engine reported of the decode (mt.py's _lp, _temp, _cr):
 * [MadeUpRules.screen] uses and removes them, and they are never stored.
 */
data class TranscriptLine(
    /** Seconds from the start of the audio; null for an untimed note or a plain line of a loaded text. */
    val t: Double?,
    val end: Double? = null,
    val lang: String? = null,
    /** The probability of [lang], rounded to 2 decimals (1.0 for a forced language). */
    val conf: Double = 1.0,
    /** The spoken text; null for a note. */
    val text: String? = null,
    /** The note text; null for speech. */
    val note: String? = null,
    /** A language outside the chosen ones that Whisper was sure of, or a chunk without probabilities. */
    val guess: Boolean = false,
    val speaker: String? = null,
    /** Why the line is one Whisper made up on noise ([MadeUpRules.screen]); such a line is kept in a checkpoint only. */
    val madeUp: String? = null,
    val logprob: Double? = null,
    val temperature: Double? = null,
    val compression: Double? = null,
    /** The signs that Whisper may have made the line up, strongest first ([Doubt.mark]); empty: none. */
    val doubt: List<String> = emptyList(),
    /** The signs weigh [Doubt.STRENGTH] or more: the line is greyed and marked `[doubtful: signs]` in the files. */
    val doubtful: Boolean = false,
) {
    val isNote: Boolean get() = note != null

    /** Python's `"text" in line`. */
    val isSpeech: Boolean get() = text != null

    /** The keys mt.py writes: a note is {t, note}; speech is {t, end, lang, conf, text}, guess only when true, speaker
     *  and made_up only when set, doubt only when there are signs, doubtful only when true. `t` is written as null when
     *  there is none. */
    fun toJson(): Json {
        note?.let { return Json.obj("t" to Json.of(t), "note" to Json.Str(it)) }
        return Json.obj(
            "t" to Json.of(t),
            "end" to end?.let { Json.Num(it) },
            "lang" to Json.of(lang),
            "conf" to Json.Num(conf),
            "text" to Json.Str(text ?: ""),
            "guess" to if (guess) Json.Bool(true) else null,
            "speaker" to speaker?.let(Json::Str),
            "made_up" to madeUp?.let(Json::Str),
            "doubt" to if (doubt.isNotEmpty()) Json.of(doubt) else null,
            "doubtful" to if (doubtful) Json.Bool(true) else null,
        )
    }

    companion object {
        fun speech(t: Double?, lang: String?, conf: Double, text: String, end: Double? = null, guess: Boolean = false,
                   speaker: String? = null) =
            TranscriptLine(t = t, end = end, lang = lang, conf = conf, text = text, guess = guess, speaker = speaker)

        /** A note; [t] null writes `# text`, a time writes `# [hh:mm:ss] text`. */
        fun note(text: String, t: Double?) = TranscriptLine(t = t, note = text)

        fun fromJson(v: Json): TranscriptLine {
            v["note"].string?.let { return note(it, v["t"].double) }
            return TranscriptLine(
                t = v["t"].double, end = v["end"].double, lang = v["lang"].string, conf = v["conf"].double ?: 1.0,
                text = v["text"].string ?: "", guess = v["guess"].bool ?: false, speaker = v["speaker"].string,
                madeUp = v["made_up"].string, doubt = v["doubt"].strings, doubtful = v["doubtful"].bool ?: false,
            )
        }
    }
}

/** One segment the engine decoded: times in seconds from the start of its chunk. */
data class DecodedSegment(
    val start: Double,
    val end: Double,
    val text: String,
    /** The segment's average log-probability, its fallback temperature and compression ratio; null when not known. */
    val logprob: Double? = null,
    val temperature: Double? = null,
    val compression: Double? = null,
)

/** Why a recording was paused, written after the pause note. */
enum class PauseReason(val text: String) {
    PHONE_CALL("phone call"),
    OTHER_APP("another app took the microphone");

    companion object {
        fun fromText(text: String?): PauseReason? = entries.firstOrNull { it.text == text }
    }
}

object Transcript {
    /** mt.py ZWSP: put in front of a text that starts with "<" when the line has no speaker, and of a text that starts
     *  like the mark ([Doubt.MARK]). */
    const val ZWSP = "\u200B"

    /** mt.py:54 LOW_CONF: below it the tag is written as a guess, `[xx?]`. */
    const val LOW_CONF = 0.5

    /** mt.py:22 RATE. */
    const val RATE = 16000

    /** hms (mt.py:1843-1845): whole seconds, cut; hours with two or more digits. */
    fun hms(seconds: Double): String {
        val t = PyText.truncate(seconds)
        return PyText.pad2(Math.floorDiv(t, 3600L)) + ":" + PyText.pad2(Math.floorDiv(Math.floorMod(t, 3600L), 60L)) + ":" +
            PyText.pad2(Math.floorMod(t, 60L))
    }

    /** fmt (mt.py) without speaker renames: one line of a transcript file. [text], when not null or empty, is written
     *  in place of the line's own (a translation). A doubtful line has the mark after the speaker:
     *  `[doubtful: s1, s2] `, or `[doubtful] ` without signs. */
    fun format(line: TranscriptLine, text: String? = null): String {
        line.note?.let { note -> return "# " + (line.t?.let { "[${hms(it)}] " } ?: "") + note }
        val body = if (!text.isNullOrEmpty()) text else line.text ?: ""
        val t = line.t ?: return body
        val tag = (line.lang ?: "") + if (line.conf < LOW_CONF || line.guess) "?" else ""
        val speaker = line.speaker ?: ""
        val who = if (speaker.isEmpty()) "" else "<$speaker> "
        val mark = if (line.doubtful) Doubt.MARK + (if (line.doubt.isEmpty()) "" else ": " + line.doubt.joinToString(", ")) + "] "
                   else ""
        val written = if ((who.isEmpty() && body.startsWith("<")) || body.startsWith(Doubt.MARK)) ZWSP + body else body
        return "[${hms(t)}] [$tag] $who$mark$written"
    }

    /** render (mt.py:5663-5665): every line and LF. [texts] (a translation) are paired as zip() pairs them, so the
     *  shorter list decides how many lines are written; null or empty: the lines' own texts. */
    fun render(lines: List<TranscriptLine>, texts: List<String?>? = null): String {
        val out = StringBuilder()
        if (texts.isNullOrEmpty()) {
            for (line in lines) out.append(format(line)).append('\n')
        } else {
            for (k in 0 until minOf(lines.size, texts.size)) out.append(format(lines[k], texts[k])).append('\n')
        }
        if (out.isEmpty()) out.append('\n')                // "\n".join([]) + "\n"
        return out.toString()
    }

    /** parse_transcript (mt.py): our own lines and notes; any other non-empty line is kept as plain text. `[xx?]`
     *  reads back as conf 0.0, `[xx]` as 1.0; the mark of a doubtful line as `doubtful` and its signs as `doubt`. */
    fun parse(text: String): List<TranscriptLine> {
        val lines = ArrayList<TranscriptLine>()
        for (rawLine in PyText.splitLines(text)) {
            val s = PyText.codePoints(rawLine)
            val r = PyText.strip(s)
            if (r.isEmpty()) continue
            val from = r.first
            val to = r.last + 1
            val note = matchNote(s, from, to)
            if (note != null) {
                lines.add(TranscriptLine.note(PyText.string(s, note.second, to), note.first?.toDouble()))
                continue
            }
            val m = matchSpeech(s, from, to)
            if (m != null) {
                var body = m.body
                if (body < to && s[body] == 0x200B) body++
                lines.add(
                    TranscriptLine(
                        t = m.t.toDouble(), lang = PyText.string(s, m.langFrom, m.langTo), conf = if (m.guess) 0.0 else 1.0,
                        text = PyText.string(s, body, to),
                        speaker = m.speaker?.let { PyText.string(s, it.first, it.last + 1) },
                        doubt = m.doubt ?: emptyList(), doubtful = m.doubt != null,
                    ),
                )
            } else {
                lines.add(TranscriptLine(t = null, lang = null, conf = 1.0, text = PyText.string(s, from, to)))
            }
        }
        return lines
    }

    /** translation_file_name (mt.py:5708-5711): `<stem>.<Language>.txt`, every run of characters other than letters,
     *  digits, `_` and `-` made one `_`, `_` trimmed from the ends; "translation" when nothing is left. */
    fun translationFileName(stem: String, language: String): String {
        val out = StringBuilder()
        var inRun = false
        for (cp in PyText.codePoints(language)) {
            if (PyText.isWord(cp) || cp == '-'.code) {
                out.appendCodePoint(cp)
                inRun = false
            } else if (!inRun) {
                out.append('_')
                inRun = true
            }
        }
        val name = out.toString().trim('_')
        return "$stem.${name.ifEmpty { "translation" }}.txt"
    }

    /** The transcript file of an export folder (FORMAT.md section 3). */
    fun transcriptFileName(stem: String) = "$stem.transcript.txt"

    /** round(seconds, 1) as Python rounds it: the time of a note mt.py writes at a chunk's start (round(a / RATE, 1)) or
     *  at the end of the audio (round(total, 1)). */
    fun lineTime(seconds: Double): Double = PyText.round(seconds, 1)

    /** in_time_order (mt.py:4116-4118), with untimed notes first: a stable sort by time. */
    fun inTimeOrder(lines: List<TranscriptLine>): List<TranscriptLine> = lines.sortedWith(compareBy(nullsFirst()) { it.t })

    /** segment_lines (mt.py:4006-4022): the lines of decoded segments of a chunk that starts at sample [a]; times rounded
     *  to 0.1 s as Python rounds; empty segments left out. */
    fun segmentLines(segments: List<DecodedSegment>, a: Long, lang: String, conf: Double, guess: Boolean,
                     speaker: String? = null): List<TranscriptLine> {
        val start = a.toDouble() / RATE
        return segments.mapNotNull { s ->
            val text = PyText.strip(s.text)
            if (text.isEmpty()) return@mapNotNull null
            TranscriptLine(
                t = PyText.round(start + s.start, 1), end = PyText.round(start + s.end, 1), lang = lang, conf = conf,
                text = text, guess = guess, speaker = speaker?.ifEmpty { null },
                logprob = s.logprob, temperature = s.temperature, compression = s.compression,
            )
        }
    }

    // Notes

    /** pause_note (mt.py:974-978): `[hh:mm:ss] Paused here for 2 min 5 s`, then ` (phone call)` or ` (another app
     *  took the microphone)` when that was the cause (FORMAT.md). [headerNotes] places it at its time. */
    fun pauseNote(recordedS: Double, pausedS: Double, reason: PauseReason? = null): String {
        val paused = PyText.roundToLong(pausedS)
        val length = if (paused >= 60) "${Math.floorDiv(paused, 60L)} min ${Math.floorMod(paused, 60L)} s" else "$paused s"
        return "[${hms(recordedS)}] Paused here for $length" + (reason?.let { " (${it.text})" } ?: "")
    }

    /** doubt_note (mt.py): how many lines [Doubt.mark] marked doubtful; [track] is mt.py's position[0], null on the
     *  phone (one track). */
    fun doubtNote(count: Int, track: Int? = null): String {
        val them = if (count == 1) "it" else "them"
        return "$count line${if (count != 1) "s" else ""}" + (track?.let { " on track $it" } ?: "") +
            " marked doubtful: Whisper may have made $them up (the mark names the signs); kept, check $them against the audio"
    }

    /** made_up_note (mt.py:4001-4003); [track] is mt.py's position[0], null on the phone (one track). */
    fun madeUpNote(count: Int, track: Int? = null): String =
        "$count line${if (count != 1) "s" else ""} that Whisper makes up on noise (subtitle credits, outros said again and " +
            "again) ${if (count == 1) "was" else "were"} left out" + (track?.let { " on track $it" } ?: "")

    /** decode_chunk (mt.py:4076, 4086): a chunk, or a piece of one, that gave no text; seconds rounded as Python
     *  rounds. */
    fun notRecognisedNote(seconds: Double) = "speech not recognised for ${PyText.roundToLong(seconds)} s"

    /** transcribe_lines (mt.py:2253): a chunk whose decoding failed; [error] is "<type>: <message>". */
    fun chunkFailedNote(error: String) = "chunk failed ($error)"

    /** transcribe_lines (mt.py:2303-2305): how much of the speech found was decoded. */
    fun coverageNote(speechS: Double, unrecognisedS: Double) =
        "decoded ${PyText.roundToLong(100 * (speechS - unrecognisedS) / speechS)} % of the speech found" +
            " (${PyText.roundToLong(unrecognisedS)} s not recognised)"

    /**
     * The phone's engine note (FORMAT.md): `Transcribed on the phone (<device>) with <model>, <engine>`, where the engine
     * names the speech engine and the voice detector, e.g. `whisper.cpp 1.9.6, Silero VAD 6.2.0`.
     */
    fun engineNote(device: String, model: String, engine: String) = "Transcribed on the phone ($device) with $model, $engine"

    /** The phone's note for a recording the app was closed during (FORMAT.md), placed at its time by [headerNotes]. */
    fun appClosedNote(recordedS: Double) = "[${hms(recordedS)}] The recording stopped here: the app was closed"

    /** Android's microphone note (FORMAT.md): `Microphone source: UNPROCESSED` or `VOICE_RECOGNITION`. */
    fun micSourceNote(source: String) = "Microphone source: $source"

    /** header_notes (mt.py:4090-4102): notes given at the start; `[hh:mm:ss] text` is placed at that time, anything
     *  else at t 0. */
    fun headerNotes(notes: List<String>): List<TranscriptLine> {
        val out = ArrayList<TranscriptLine>()
        for (n in notes) {
            val s = PyText.codePoints(n)
            val r = PyText.strip(s)
            if (r.isEmpty()) continue
            val timed = matchTimedNote(s, r.first, r.last + 1)
            out.add(if (timed != null) TranscriptLine.note(PyText.string(s, timed.second, r.last + 1), timed.first.toDouble())
                    else TranscriptLine.note(n, 0.0))
        }
        return out
    }

    // The line patterns, as Python's re reads them, on code points s[from, to).

    /** `[h+:mm:ss]` at [at] (\d is any decimal digit, as in Python): the seconds and the index after `]`. */
    private fun matchTime(s: IntArray, at: Int, to: Int): Pair<Long, Int>? {
        var k = at
        if (k >= to || s[k] != '['.code) return null
        k++
        var hours = 0L
        var digits = 0
        while (k < to) {
            val d = PyText.digit(s[k]) ?: break
            if (digits >= 15) return null                  // more hours than a double holds exactly: not a time
            hours = hours * 10 + d
            digits++
            k++
        }
        if (digits == 0 || k >= to || s[k] != ':'.code) return null
        k++
        val m1 = if (k < to) PyText.digit(s[k]) else null
        val m2 = if (k + 1 < to) PyText.digit(s[k + 1]) else null
        if (m1 == null || m2 == null) return null
        k += 2
        if (k >= to || s[k] != ':'.code) return null
        k++
        val s1 = if (k < to) PyText.digit(s[k]) else null
        val s2 = if (k + 1 < to) PyText.digit(s[k + 1]) else null
        if (s1 == null || s2 == null) return null
        k += 2
        if (k >= to || s[k] != ']'.code) return null
        return Pair(hours * 3600 + (m1 * 10 + m2) * 60 + s1 * 10 + s2, k + 1)
    }

    /** NOTE_LINE `^# (?:\[(\d+):(\d\d):(\d\d)\] )?(.*)$` (mt.py:5616) on a stripped line: the time and where the text
     *  begins. */
    private fun matchNote(s: IntArray, from: Int, to: Int): Pair<Long?, Int>? {
        if (to - from < 2 || s[from] != '#'.code || s[from + 1] != ' '.code) return null
        val time = matchTime(s, from + 2, to)
        if (time != null && time.second < to && s[time.second] == ' '.code) return Pair(time.first, time.second + 1)
        return Pair(null, from + 2)
    }

    /** [doubt]: the signs of the mark, empty for `[doubtful] `; null without a mark. */
    private class SpeechMatch(val t: Long, val langFrom: Int, val langTo: Int, val guess: Boolean, val speaker: IntRange?,
                              val doubt: List<String>?, val body: Int)

    /** LINE (mt.py) on a stripped line:
     *  `^\[(\d+):(\d\d):(\d\d)\] \[([^\]?\s]+)(\?)?\] (?:<([^<>]+)> )?(\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] )?(.*)$` */
    private fun matchSpeech(s: IntArray, from: Int, to: Int): SpeechMatch? {
        val (t, after) = matchTime(s, from, to) ?: return null
        var k = after
        if (k + 1 >= to || s[k] != ' '.code || s[k + 1] != '['.code) return null
        k += 2
        val tagStart = k
        while (k < to && s[k] != ']'.code && s[k] != '?'.code && !PyText.isSpace(s[k])) k++
        if (k == tagStart) return null
        val tagEnd = k
        var guess = false
        if (k < to && s[k] == '?'.code) {
            guess = true
            k++
        }
        // "] " must follow: a line that ends right after the tag has no space for `(.*)` to follow.
        if (k + 1 >= to || s[k] != ']'.code || s[k + 1] != ' '.code) return null
        k += 2
        var speaker: IntRange? = null
        if (k < to && s[k] == '<'.code) {
            var j = k + 1
            while (j < to && s[j] != '<'.code && s[j] != '>'.code) j++
            if (j > k + 1 && j + 1 < to && s[j] == '>'.code && s[j + 1] == ' '.code) {
                speaker = (k + 1) until j
                k = j + 2
            }
        }
        val mark = matchMark(s, k, to)
        return SpeechMatch(t, tagStart, tagEnd, guess, speaker, mark?.first, mark?.second ?: k)
    }

    /** `\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] ` at [from]: the signs and where the text begins. A sign is
     *  an ASCII small letter, then small letters and "-"; anything else is no mark, and stays in the text. */
    private fun matchMark(s: IntArray, from: Int, to: Int): Pair<List<String>, Int>? {
        val head = PyText.codePoints(Doubt.MARK)
        if (to - from < head.size) return null
        for (j in head.indices) if (s[from + j] != head[j]) return null
        var k = from + head.size
        val signs = ArrayList<String>()
        if (k + 1 < to && s[k] == ':'.code && s[k + 1] == ' '.code) {
            k += 2
            while (true) {
                val start = k
                if (k >= to || s[k] !in 'a'.code..'z'.code) return null
                while (k < to && (s[k] in 'a'.code..'z'.code || s[k] == '-'.code)) k++
                signs.add(PyText.string(s, start, k))
                if (k + 1 < to && s[k] == ','.code && s[k + 1] == ' '.code) k += 2 else break
            }
        }
        if (k + 1 >= to || s[k] != ']'.code || s[k + 1] != ' '.code) return null
        return Pair(signs, k + 2)
    }

    /** header_notes' `\[(\d+):(\d\d):(\d\d)\]\s+(.+)$` (re.match on the stripped note): the time and where the text
     *  begins. */
    private fun matchTimedNote(s: IntArray, from: Int, to: Int): Pair<Long, Int>? {
        val (t, after) = matchTime(s, from, to) ?: return null
        var k = after
        while (k < to && PyText.isSpace(s[k])) k++
        if (k == after || k >= to) return null
        for (j in k until to) if (s[j] == '\n'.code) return null    // `.` does not match a line end
        return Pair(t, k)
    }
}
