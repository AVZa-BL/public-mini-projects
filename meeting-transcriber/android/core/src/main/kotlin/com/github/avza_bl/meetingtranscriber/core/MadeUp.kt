package com.github.avza_bl.meetingtranscriber.core

import java.io.ByteArrayOutputStream
import java.io.File
import java.text.Normalizer
import java.util.regex.Pattern
import java.util.zip.Deflater

// The made-up line filter of mt.py (mt.py:3784-3998): what Whisper writes on noise (subtitle credits, a video's
// outros) is marked and left out. The patterns and constants come from shared/made_up.json, generated from mt.py; the
// logic is ported here: _made_up_kind (mt.py:3800-3817), _sentences (3820-3830), _sentence_kinds (3833-3840),
// _stretched (3843-3852), _overhangs (3855-3858), _failed (3861-3867), made_up (3870-3896), _trim_credits
// (3899-3917), screen_made_up (3920-3941), without_made_up (3944-3945), outro_key and is_outro (3948-3956),
// drop_repeated_outros (3962-3970), mark_repeated_outros (3973-3998), and the final pass of transcribe_lines
// (2261-2264, 2297-2301). Added in 1.16.0: _has_word (mt.py:4245-4248), _no_duration (4251-4254) and _cut_loops
// (4257-4282).
//
// Matching follows made_up.json's "flags": the text matched is the match key (NFKC, runs of white space made one space,
// ends trimmed, U+0130 and U+0131 read as "i", U+00DF and U+1E9E as U+E000), and every pattern of "lists" is
// case-insensitive with Unicode-aware classes. java.util.regex needs CASE_INSENSITIVE, UNICODE_CASE and
// UNICODE_CHARACTER_CLASS for that on a JVM; on Android it is ICU, which takes CASE_INSENSITIVE only (its classes are
// always Unicode, and Android documents UNICODE_CHARACTER_CLASS as not supported). The patterns carry Python's \w, \W
// and \b written out (tools/export_shared.py), because ICU and Java count combining marks and joiners as word
// characters. The sentence split, the word and space classes and the outro key are Python's, ported by hand, because
// Java's \s and \w differ from Python's.

enum class MadeUpKind(val id: String) {
    ALWAYS("always"), MEDIA("media"), DOUBTFUL("doubtful"), MEETING("meeting"), SHORT("short");

    companion object {
        fun fromId(id: String?): MadeUpKind? = entries.firstOrNull { it.id == id }
    }
}

/** "recording": the phone's own audio.wav (a video's outro is dropped by its text); "media": an imported file. */
enum class ScreenContext(val id: String) {
    RECORDING("recording"), MEDIA("media");

    companion object {
        fun fromId(id: String?): ScreenContext? = entries.firstOrNull { it.id == id }
    }
}

/** Which regex engine compiles the patterns, and so which flags they need (made_up.json "flags"). */
enum class RegexEngine(val listFlags: Int, val captionFlags: Int) {
    /** A desktop JVM (the unit tests). */
    JVM(
        Pattern.CASE_INSENSITIVE or Pattern.UNICODE_CASE or Pattern.UNICODE_CHARACTER_CLASS,
        Pattern.UNICODE_CASE or Pattern.UNICODE_CHARACTER_CLASS,
    ),

    /** Android's java.util.regex, which is ICU. */
    ANDROID(Pattern.CASE_INSENSITIVE, 0);

    companion object {
        /** Android's VM vendor is "The Android Project". */
        fun current(): RegexEngine =
            if (System.getProperty("java.vm.vendor")?.contains("Android") == true) ANDROID else JVM
    }
}

/** made_up.json "constants". */
data class MadeUpConstants(
    val overhangS: Double,
    val stretchedMinS: Double,
    val stretchedFactor: Double,
    val lettersPerS: Double,
    val widePerS: Double,
    val wideChars: String,
    val failedLogprob: Double,
    val failedCompression: Double,
    val repeatTimes: Int,
    val lowConf: Double,
    val noDurationS: Double,
    val loopTimes: Int,
    val loopKeep: Int,
    val loopWords: Int,
) {
    companion object {
        fun fromJson(v: Json) = MadeUpConstants(
            v["overhang_s"].double!!, v["stretched_min_s"].double!!, v["stretched_factor"].double!!,
            v["letters_per_s"].double!!, v["wide_per_s"].double!!, v["wide_chars"].string!!, v["failed_logprob"].double!!,
            v["failed_compression"].double!!, v["repeat_times"].int!!, v["low_conf"].double!!,
            v["no_duration_s"].double!!, v["loop_times"].int!!, v["loop_keep"].int!!, v["loop_words"].int!!,
        )
    }
}

class MadeUpException(message: String) : IllegalArgumentException(message)

/** shared/made_up.json, compiled, and the filter's rules. Thread-safe: a compiled Pattern is immutable. */
class MadeUpRules private constructor(
    val digest: String,
    val constants: MadeUpConstants,
    val engine: RegexEngine,
    private val caption: Pattern,
    private val lists: Map<MadeUpKind, List<Pattern>>,
) {
    /** How many patterns each list has. */
    val listSizes: Map<MadeUpKind, Int> get() = lists.mapValues { it.value.size }

    companion object {
        /** mt.py:3959 REPEATED: the made_up value of an outro that came repeat_times times. */
        const val REPEATED_OUTRO = "an outro said again and again"

        // The rules this file ports by hand, as made_up.json writes them: a change in mt.py stops the load.
        const val SENTENCE_SPLIT = """[.!?…]+\s+|[。！？]+"""
        const val INITIAL_GUARD = """(?:^|\s)\w$"""
        const val WIDE_CHARS = "[\\u3040-\\u30ff\\u3400-\\u9fff\\uac00-\\ud7af]"
        val ORDER = listOf("caption|always", "media", "doubtful", "meeting", "short")
        const val WORD_CHAR = """[^\W_]"""
        const val LOOP_SPLIT = "str.split"

        fun parse(text: String, engine: RegexEngine = RegexEngine.current()): MadeUpRules {
            val v = Json.parse(text)
            val schema = v["schema"].int
            if (schema != 1) throw MadeUpException("made_up.json: schema $schema, expected 1")
            if (v["sentence_split"].string != SENTENCE_SPLIT) throw MadeUpException("rule changed: sentence_split")
            if (v["initial_guard"].string != INITIAL_GUARD) throw MadeUpException("rule changed: initial_guard")
            if (v["word_char"].string != WORD_CHAR) throw MadeUpException("rule changed: word_char")
            if (v["loop_split"].string != LOOP_SPLIT) throw MadeUpException("rule changed: loop_split")
            val constants = MadeUpConstants.fromJson(v["constants"])
            if (constants.wideChars != WIDE_CHARS) throw MadeUpException("rule changed: wide_chars")
            if (v["order"].strings.map { it.substringBefore(' ') } != ORDER) throw MadeUpException("rule changed: order")
            fun compile(p: String, flags: Int): Pattern =
                try {
                    Pattern.compile(p, flags)
                } catch (e: IllegalArgumentException) {
                    throw MadeUpException("made_up.json: a pattern does not compile (${e.message}): $p")
                }
            val lists = MadeUpKind.entries.associateWith { kind ->
                val patterns = v["lists"][kind.id]
                if (patterns !is Json.Arr) throw MadeUpException("made_up.json: no list ${kind.id}")
                patterns.strings.map { compile(it, engine.listFlags) }
            }
            // The caption is case-sensitive: its music words carry (?i:...).
            val caption = compile(v["caption"].string ?: throw MadeUpException("made_up.json: no caption"), engine.captionFlags)
            return MadeUpRules(v["digest"].string ?: "", constants, engine, caption, lists)
        }

        fun read(file: File, engine: RegexEngine = RegexEngine.current()) = parse(file.readText(Charsets.UTF_8), engine)

        /** without_made_up (mt.py:3944-3945). */
        fun withoutMadeUp(lines: List<TranscriptLine>): List<TranscriptLine> = lines.filter { it.madeUp.isNullOrEmpty() }

        /**
         * Whisper's compression ratio of a decoded text: its UTF-8 bytes / the bytes zlib makes of them (level 6, the
         * zlib format), as openai-whisper and faster-whisper compute it (len(b) / len(zlib.compress(b))). Those compute
         * it over the text of a whole 30 s window, which every segment of that window then carries.
         */
        fun compressionRatio(text: String): Double {
            val bytes = text.toByteArray(Charsets.UTF_8)
            val deflater = Deflater(Deflater.DEFAULT_COMPRESSION)
            try {
                deflater.setInput(bytes)
                deflater.finish()
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(4096)
                while (!deflater.finished()) out.write(buffer, 0, deflater.deflate(buffer))
                return bytes.size.toDouble() / out.size()
            } finally {
                deflater.end()
            }
        }

        /**
         * The compression ratio faster-whisper gives every segment of one decoded 30 s window (transcribe.py:1468-1469 at
         * v1.2.1): that of the window's whole text, stripped. [texts]: the texts of the window's segments, in order.
         */
        fun windowCompressionRatio(texts: List<String>): Double = compressionRatio(PyText.strip(texts.joinToString("")))

        /** `line.get("end") or line["t"]`. */
        internal fun endOf(line: TranscriptLine): Double = line.end?.takeIf { it != 0.0 } ?: line.t ?: 0.0

        /** made_up.json "word_char" (Python's \w without "_"): a letter or a digit. */
        private fun isLetterOrDigit(cp: Int) = PyText.isWord(cp) && cp != '_'.code

        /** Python's str.split() (made_up.json "loop_split"): the words of a text between runs of white space. */
        fun words(text: String): List<String> {
            val s = PyText.codePoints(text)
            val words = ArrayList<String>()
            var k = 0
            while (k < s.size) {
                while (k < s.size && PyText.isSpace(s[k])) k++
                val start = k
                while (k < s.size && !PyText.isSpace(s[k])) k++
                if (k > start) words.add(PyText.string(s, start, k))
            }
            return words
        }

        /**
         * _has_word (mt.py): a letter or a digit after NFKC. A line of punctuation, symbols or a lone combining mark is
         * nothing anybody said.
         */
        fun hasWord(text: String): Boolean =
            PyText.codePoints(Normalizer.normalize(text, Normalizer.Form.NFKC)).any(::isLetterOrDigit)
    }

    // Text keys

    /** _made_up_kind's `plain` (mt.py:3802): NFKC, runs of white space made one space, ends trimmed. */
    private fun plain(text: String): IntArray {
        val out = ArrayList<Int>(text.length)
        var space = false
        for (cp in PyText.codePoints(Normalizer.normalize(text, Normalizer.Form.NFKC))) {
            if (PyText.isSpace(cp)) {
                if (!space) out.add(' '.code)
                space = true
            } else {
                out.add(cp)
                space = false
            }
        }
        val a = out.toIntArray()
        val r = PyText.strip(a)
        return a.copyOfRange(r.first, r.last + 1)
    }

    /**
     * The match key of a `plain` text: U+0130 and U+0131 read as "i" (Python's re.I equates them with i, ICU does not),
     * U+00DF and U+1E9E as U+E000 (ICU's case-insensitive matching folds them to "ss", Python's does not; the exported
     * word class counts U+E000 as a letter). One code point for one, so the indices stay.
     */
    private fun keyOf(plain: IntArray): String {
        val out = StringBuilder()
        for (cp in plain) {
            out.appendCodePoint(
                when (cp) {
                    0x130, 0x131 -> 'i'.code
                    0xDF, 0x1E9E -> 0xE000
                    else -> cp
                },
            )
        }
        return out.toString()
    }

    /** The text the patterns are matched against (made_up.json "flags"; core_vectors.json made_up.match_key). */
    fun matchKey(text: String): String = keyOf(plain(text))

    /** Python's pattern.match(text): a match that starts at the start of the text. */
    private fun Pattern.matchesAtStart(key: String) = matcher(key).lookingAt()

    /** _made_up_kind (mt.py:3800-3817): the kind of one sentence, or null. */
    fun kind(sentence: String): MadeUpKind? {
        val plain = plain(sentence)
        if (plain.isEmpty()) return null
        val key = keyOf(plain)
        fun any(kind: MadeUpKind) = lists.getValue(kind).any { it.matchesAtStart(key) }
        if (caption.matchesAtStart(key) || any(MadeUpKind.ALWAYS)) return MadeUpKind.ALWAYS
        // A question is never a video's phrase: a "?" in the run of non-word characters at the end, [\W_]*$.
        var k = plain.size
        while (k > 0 && (!PyText.isWord(plain[k - 1]) || plain[k - 1] == '_'.code)) k--
        var asked = false
        for (j in k until plain.size) if (plain[j] == '?'.code) asked = true
        if (!asked && any(MadeUpKind.MEDIA)) return MadeUpKind.MEDIA
        for (kind in listOf(MadeUpKind.DOUBTFUL, MadeUpKind.MEETING, MadeUpKind.SHORT)) if (any(kind)) return kind
        return null
    }

    /** _sentences (mt.py:3820-3830): a line's sentences, cut after . ! ? … followed by white space and after 。！？, not
     *  after an initial ("А. Синецкая"). */
    fun sentences(text: String): List<String> {
        val s = PyText.codePoints(text)
        fun isEnd(cp: Int) = cp == '.'.code || cp == '!'.code || cp == '?'.code || cp == '…'.code
        fun isWide(cp: Int) = cp == '。'.code || cp == '！'.code || cp == '？'.code
        val parts = ArrayList<String>()
        var start = 0
        var k = 0
        while (k < s.size) {
            var matchEnd = -1
            if (isEnd(s[k])) {
                var j = k
                while (j < s.size && isEnd(s[j])) j++
                if (j < s.size && PyText.isSpace(s[j])) {
                    while (j < s.size && PyText.isSpace(s[j])) j++
                    matchEnd = j
                }
            } else if (isWide(s[k])) {
                var j = k
                while (j < s.size && isWide(s[j])) j++
                matchEnd = j
            }
            if (matchEnd < 0) {
                k++
                continue
            }
            if (s[k] == '.'.code && endsWithInitial(s, start, k)) {
                k = matchEnd                               // a single letter and a dot: an initial, not a sentence end
                continue
            }
            val r = PyText.strip(s, start, matchEnd)
            parts.add(PyText.string(s, r.first, r.last + 1))
            start = matchEnd
            k = matchEnd
        }
        val rest = PyText.strip(s, start, s.size)
        if (!rest.isEmpty()) parts.add(PyText.string(s, rest.first, rest.last + 1))
        return parts.filter { it.isNotEmpty() }
    }

    /** re.search(r"(?:^|\s)\w$", text) on s[from, to): one word character at the end, at the start or after white space
     *  ($ also before a final line end). */
    private fun endsWithInitial(s: IntArray, from: Int, to: Int): Boolean {
        fun initial(end: Int): Boolean {
            if (end <= from || !PyText.isWord(s[end - 1])) return false
            return end - 1 == from || PyText.isSpace(s[end - 2])
        }
        if (initial(to)) return true
        return to > from && s[to - 1] == '\n'.code && initial(to - 1)
    }

    /** _sentence_kinds (mt.py:3833-3840): the kinds of a line's sentences; the last two count as one credit when joined
     *  they are one ("Untertitelung. BR 2018"). */
    fun sentenceKinds(text: String): List<MadeUpKind?> {
        val parts = sentences(text)
        val kinds = parts.map { kind(it) }.toMutableList<MadeUpKind?>()
        if (kinds.isEmpty()) kinds.add(null)
        if (parts.size >= 2 && kind(parts.takeLast(2).joinToString(" ")) == MadeUpKind.ALWAYS) {
            kinds[kinds.size - 2] = MadeUpKind.ALWAYS
            kinds[kinds.size - 1] = MadeUpKind.ALWAYS
        }
        return kinds
    }

    // The signs

    /** _stretched (mt.py:3843-3852): at least 5 s, and 2.5 times as long as its words take to say. */
    private fun stretched(line: TranscriptLine): Boolean {
        val seconds = endOf(line) - (line.t ?: 0.0)
        var wide = 0
        var words = 0
        for (cp in PyText.codePoints(line.text ?: "")) {
            if (cp in 0x3040..0x30FF || cp in 0x3400..0x9FFF || cp in 0xAC00..0xD7AF) wide++
            if (PyText.isWord(cp)) words++
        }
        val letters = words - wide
        val k = constants
        return seconds >= k.stretchedMinS && seconds >= k.stretchedFactor * (letters / k.lettersPerS + wide / k.widePerS)
    }

    /** _overhangs (mt.py:3855-3858): timed overhang_s or more past the end of its chunk's audio. */
    private fun overhangs(line: TranscriptLine, audioEnd: Double?): Boolean =
        audioEnd != null && endOf(line) - audioEnd >= constants.overhangS

    /** _failed (mt.py:3861-3867): the decode still failed Whisper's thresholds after its temperature fallback. */
    private fun failed(line: TranscriptLine): Boolean {
        if ((line.temperature ?: 0.0) <= 0) return false
        val lp = line.logprob
        return (lp != null && lp < constants.failedLogprob) || (line.compression ?: 0.0) > constants.failedCompression
    }

    /** _no_duration (mt.py): an end (null or 0 is not known, as in [endOf]) and no more than no_duration_s after t. */
    private fun noDuration(line: TranscriptLine): Boolean {
        val end = line.end ?: return false
        return end != 0.0 && end - (line.t ?: 0.0) <= constants.noDurationS
    }

    /**
     * _cut_loops (mt.py): every decode loop (loop_times or more copies in a row of the same 1 to loop_words words) cut
     * to loop_keep copies and a word "…"; the text itself when there is none. Words are split at white space as
     * Python's str.split() (made_up.json "loop_split") and compared by their letters and digits, case folded (NFKC,
     * then str.casefold, then "word_char"); a word with no letter or digit never starts a copy. A cut line's words are
     * joined by one space. Cutting again changes nothing.
     */
    fun cutLoops(text: String): String {
        val words = words(text)
        val keys = words.map(::wordKey)
        val c = constants
        val out = ArrayList<String>()
        var cut = false
        var at = 0
        while (at < words.size) {
            var looped = false
            for (n in 1..c.loopWords) {
                if (at + n > keys.size) continue
                val gram = keys.subList(at, at + n)
                if (gram.any { it.isEmpty() }) continue
                var copies = 1
                while (at + (copies + 1) * n <= keys.size &&
                    keys.subList(at + copies * n, at + (copies + 1) * n) == gram
                ) {
                    copies++
                }
                if (copies >= c.loopTimes) {
                    out.addAll(words.subList(at, minOf(at + n * c.loopKeep, words.size)))
                    out.add("…")
                    at += n * copies
                    cut = true
                    looped = true
                    break
                }
            }
            if (!looped) {
                out.add(words[at])
                at++
            }
        }
        return if (cut) out.joinToString(" ") else text
    }

    /** _word_key (mt.py): a word as loops compare it ([cutLoops], [Doubt.looped]): its letters and digits, case folded
     *  (NFKC, then str.casefold, then "word_char"); empty for a word with none. */
    fun wordKey(word: String): List<Int> =
        CaseFold.fold(Normalizer.normalize(word, Normalizer.Form.NFKC)).filter(::isLetterOrDigit)

    /**
     * made_up (mt.py:3870-3896): why a spoken line is one Whisper made up on noise, or null. In every context a line
     * without a letter or digit ([hasWord]) and a line without duration ([noDuration]) are made up.
     */
    fun madeUp(line: TranscriptLine, alone: Boolean = true, audioEnd: Double? = null,
               context: ScreenContext = ScreenContext.MEDIA): String? {
        val outro = setOf(MadeUpKind.MEDIA, MadeUpKind.DOUBTFUL, MadeUpKind.MEETING)
        val text = line.text ?: ""
        val kinds = sentenceKinds(text)
        val whole = kind(text)
        if (whole == MadeUpKind.ALWAYS ||
            (kinds.all { it == MadeUpKind.ALWAYS || it == MadeUpKind.MEDIA } && MadeUpKind.ALWAYS in kinds)
        ) return "a subtitle credit"
        if (!hasWord(text)) return "no letter or digit"
        if (noDuration(line)) return "no duration"
        val media = whole == MadeUpKind.MEDIA || kinds.all { it == MadeUpKind.MEDIA }
        if (context == ScreenContext.RECORDING && media) return "a video's outro or channel plug"
        val over = overhangs(line, audioEnd)
        val stretched = alone && stretched(line)
        if (media && (stretched || over)) return "an outro over near-silence"
        if (media && failed(line)) return "a video's phrase Whisper itself rejected"
        // A meeting's outro that was mumbled is still said: a failed decode is no sign for it.
        if ((whole in outro || kinds.all { it in outro }) && (stretched || over)) return "an outro over near-silence"
        val short = whole == MadeUpKind.SHORT ||
            (kinds.all { it == MadeUpKind.SHORT || it in outro } && MadeUpKind.SHORT in kinds)
        if (short && alone && over) return "thanks over near-silence"
        return null
    }

    /** _trim_credits (mt.py:3899-3917): a real line without the credit sentences Whisper put before or after it.
     *  [over]: the line runs past its audio, so an outro sentence at its end comes off too; [recording]: a video's phrase
     *  at its end comes off without that sign. */
    fun trimCredits(text: String, over: Boolean = false, recording: Boolean = false): String {
        val parts = sentences(text).toMutableList()
        while (parts.size > 1) {
            val last = kind(parts.last())
            if (last == MadeUpKind.ALWAYS) {
                parts.removeAt(parts.size - 1)
            } else if (parts.size > 2 && kind(parts.takeLast(2).joinToString(" ")) == MadeUpKind.ALWAYS) {
                parts.removeAt(parts.size - 1)                  // a credit cut in two ("Untertitelung." + "BR 2018")
                parts.removeAt(parts.size - 1)
            } else if ((over && (last == MadeUpKind.MEDIA || last == MadeUpKind.DOUBTFUL || last == MadeUpKind.MEETING)) ||
                (recording && last == MadeUpKind.MEDIA)
            ) {
                parts.removeAt(parts.size - 1)
            } else {
                break
            }
        }
        while (parts.size > 1 && kind(parts[0]) == MadeUpKind.ALWAYS) parts.removeAt(0)
        return if (parts.isEmpty()) text else parts.joinToString(" ")
    }

    /** screen_made_up (mt.py:3920-3941): the lines of one chunk (or piece), with those Whisper made up marked ([madeUp]:
     *  why), credit sentences trimmed off real ones and decode loops cut ([cutLoops]). [audioEnd]: where the chunk's
     *  audio ends, in seconds (null: not known, as for a checkpoint's lines). The engine's values (logprob,
     *  temperature, compression) are removed. Screening again changes nothing. */
    fun screen(lines: List<TranscriptLine>, audioEnd: Double? = null, context: ScreenContext = ScreenContext.MEDIA):
        List<TranscriptLine> {
        val out = lines.toMutableList()
        val spoken = out.indices.filter { out[it].isSpeech }
        val alone = spoken.size == 1
        for (k in spoken) {
            if (!out[k].madeUp.isNullOrEmpty()) continue
            var why = madeUp(out[k], alone, audioEnd, context)
            if (why == null) {
                val text = out[k].text!!
                val recording = context == ScreenContext.RECORDING
                val trimmed = cutLoops(trimCredits(text, overhangs(out[k], audioEnd), recording))
                if (trimmed != text) {                          // what is left is screened too
                    out[k] = out[k].copy(text = trimmed)
                    why = madeUp(out[k], alone, audioEnd, context)
                }
            }
            if (why != null) out[k] = out[k].copy(madeUp = why)
        }
        return out.map { it.copy(logprob = null, temperature = null, compression = null) }
    }

    // Repeated outros

    /** outro_key (mt.py:3948-3950): NFKC, case folded as Python's str.casefold, runs of non-word characters made one
     *  space, ends trimmed. */
    fun outroKey(text: String): String {
        val out = ArrayList<Int>()
        var gap = false
        for (cp in CaseFold.fold(Normalizer.normalize(text, Normalizer.Form.NFKC))) {
            if (PyText.isWord(cp)) {
                out.add(cp)
                gap = false
            } else if (!gap) {
                out.add(' '.code)
                gap = true
            }
        }
        val a = out.toIntArray()
        val r = PyText.strip(a)
        return PyText.string(a, r.first, r.last + 1)
    }

    /** is_outro (mt.py:3953-3956): an outro or a video's phrase, which a real meeting says once. */
    fun isOutro(line: TranscriptLine): Boolean {
        val text = line.text ?: return false
        val k = kind(text)
        return k == MadeUpKind.DOUBTFUL || k == MadeUpKind.MEDIA
    }

    /** drop_repeated_outros (mt.py:3962-3970): the track's lines without the outros that come repeat_times times or
     *  more, and how many were left out. [leftOut]: made-up lines already taken out; they count, but are not counted
     *  again among those left out. */
    fun dropRepeatedOutros(lines: List<TranscriptLine>, leftOut: List<TranscriptLine> = emptyList(),
                           times: Int = constants.repeatTimes): Pair<List<TranscriptLine>, Int> {
        val counts = HashMap<String, Int>()
        for (line in lines + leftOut) if (isOutro(line)) counts.merge(outroKey(line.text!!), 1, Int::plus)
        val kept = lines.filter { !(isOutro(it) && (counts[outroKey(it.text!!)] ?: 0) >= times) }
        return Pair(kept, lines.size - kept.size)
    }

    /** The end of a track (transcribe_lines, mt.py:2261-2264 and 2297-2301): every chunk screened again without its
     *  audio end, the made-up lines taken out, then the repeated outros. The second value is how many lines were left
     *  out; with any, the caller adds [Transcript.madeUpNote] at the end of the audio. */
    fun finish(chunks: List<List<TranscriptLine>>, context: ScreenContext): Pair<List<TranscriptLine>, Int> {
        val kept = ArrayList<TranscriptLine>()
        val hidden = ArrayList<TranscriptLine>()
        var made = 0
        for (chunk in chunks) {
            val again = screen(chunk, context = context)
            val left = withoutMadeUp(again)
            hidden.addAll(again.filter { !it.madeUp.isNullOrEmpty() })
            made += again.size - left.size
            kept.addAll(left)
        }
        val (lines, more) = dropRepeatedOutros(kept, hidden)
        return Pair(lines, made + more)
    }
}

/**
 * mark_repeated_outros (mt.py:3973-3998) for one live track: it holds the screened lines of every chunk so far. An
 * outro that comes repeat_times times (the hidden ones count too) is marked made up from that copy on, and so are the
 * earlier copies that were shown. Not thread-safe: one track belongs to one worker.
 */
class OutroTrack(private val rules: MadeUpRules, private val times: Int = rules.constants.repeatTimes) {
    private val chunkList = ArrayList<MutableList<TranscriptLine>>()
    private val counts = HashMap<String, Int>()
    private val shown = HashMap<String, MutableList<Pair<Int, Int>>>()

    val chunks: List<List<TranscriptLine>> get() = chunkList.map { it.toList() }

    /** Every line of the track, in order. */
    val lines: List<TranscriptLine> get() = chunkList.flatten()

    /** Adds the newest chunk's screened lines and marks the repeated outros. Returns the indices of earlier chunks whose
     *  lines were marked now: those lines were shown, so the window and the checkpoint get them again. Empty: nothing
     *  shown earlier was withdrawn (mt.py's withdrawn is false). */
    fun add(lines: List<TranscriptLine>): List<Int> {
        val index = chunkList.size
        val chunk = lines.toMutableList()
        chunkList.add(chunk)
        val changed = sortedSetOf<Int>()
        for (k in chunk.indices) {
            val line = chunk[k]
            if (!rules.isOutro(line)) continue
            val key = rules.outroKey(line.text!!)
            val n = counts.merge(key, 1, Int::plus)!!
            if (n >= times) {
                if (line.madeUp.isNullOrEmpty()) chunk[k] = line.copy(madeUp = MadeUpRules.REPEATED_OUTRO)
                for ((c, l) in shown.remove(key) ?: emptyList()) {
                    chunkList[c][l] = chunkList[c][l].copy(madeUp = MadeUpRules.REPEATED_OUTRO)
                    if (c != index) changed.add(c)
                }
            } else if (line.madeUp.isNullOrEmpty()) {
                shown.getOrPut(key) { ArrayList() }.add(Pair(index, k))
            }
        }
        return changed.toList()
    }
}

/**
 * Python's str.casefold: Unicode full case folding. Java has the lower-case mapping of every code point; folding
 * differs from it for Cherokee, for U+0130 (whose full lower case is "i" and U+0307) and for the 125 code points of
 * [EXCEPTIONS] (generated from CPython 3.13, Unicode 15.1: every code point whose casefold() differs from its lower();
 * the same table as the iPhone's MadeUp.swift).
 */
object CaseFold {
    fun fold(text: String): IntArray {
        val out = ArrayList<Int>(text.length)
        for (cp in PyText.codePoints(text)) {
            when (cp) {
                in 0x13A0..0x13F5 -> out.add(cp)                       // Cherokee folds to its capitals
                in 0x13F8..0x13FD -> out.add(cp - 8)
                in 0xAB70..0xABBF -> out.add(cp - 0xAB70 + 0x13A0)
                0x130 -> {
                    out.add(0x69)
                    out.add(0x307)
                }
                else -> {
                    val folded = EXCEPTIONS[cp]
                    if (folded != null) folded.forEach(out::add) else out.add(Character.toLowerCase(cp))
                }
            }
        }
        return out.toIntArray()
    }

    private val EXCEPTIONS: Map<Int, IntArray> = mapOf(
        0xB5 to intArrayOf(0x3BC), 0xDF to intArrayOf(0x73, 0x73), 0x149 to intArrayOf(0x2BC, 0x6E),
        0x17F to intArrayOf(0x73), 0x1F0 to intArrayOf(0x6A, 0x30C), 0x345 to intArrayOf(0x3B9),
        0x390 to intArrayOf(0x3B9, 0x308, 0x301), 0x3B0 to intArrayOf(0x3C5, 0x308, 0x301), 0x3C2 to intArrayOf(0x3C3),
        0x3D0 to intArrayOf(0x3B2), 0x3D1 to intArrayOf(0x3B8), 0x3D5 to intArrayOf(0x3C6), 0x3D6 to intArrayOf(0x3C0),
        0x3F0 to intArrayOf(0x3BA), 0x3F1 to intArrayOf(0x3C1), 0x3F5 to intArrayOf(0x3B5), 0x587 to intArrayOf(0x565, 0x582),
        0x1C80 to intArrayOf(0x432), 0x1C81 to intArrayOf(0x434), 0x1C82 to intArrayOf(0x43E), 0x1C83 to intArrayOf(0x441),
        0x1C84 to intArrayOf(0x442), 0x1C85 to intArrayOf(0x442), 0x1C86 to intArrayOf(0x44A), 0x1C87 to intArrayOf(0x463),
        0x1C88 to intArrayOf(0xA64B), 0x1E96 to intArrayOf(0x68, 0x331), 0x1E97 to intArrayOf(0x74, 0x308),
        0x1E98 to intArrayOf(0x77, 0x30A), 0x1E99 to intArrayOf(0x79, 0x30A), 0x1E9A to intArrayOf(0x61, 0x2BE),
        0x1E9B to intArrayOf(0x1E61), 0x1E9E to intArrayOf(0x73, 0x73), 0x1F50 to intArrayOf(0x3C5, 0x313),
        0x1F52 to intArrayOf(0x3C5, 0x313, 0x300), 0x1F54 to intArrayOf(0x3C5, 0x313, 0x301),
        0x1F56 to intArrayOf(0x3C5, 0x313, 0x342), 0x1F80 to intArrayOf(0x1F00, 0x3B9), 0x1F81 to intArrayOf(0x1F01, 0x3B9),
        0x1F82 to intArrayOf(0x1F02, 0x3B9), 0x1F83 to intArrayOf(0x1F03, 0x3B9), 0x1F84 to intArrayOf(0x1F04, 0x3B9),
        0x1F85 to intArrayOf(0x1F05, 0x3B9), 0x1F86 to intArrayOf(0x1F06, 0x3B9), 0x1F87 to intArrayOf(0x1F07, 0x3B9),
        0x1F88 to intArrayOf(0x1F00, 0x3B9), 0x1F89 to intArrayOf(0x1F01, 0x3B9), 0x1F8A to intArrayOf(0x1F02, 0x3B9),
        0x1F8B to intArrayOf(0x1F03, 0x3B9), 0x1F8C to intArrayOf(0x1F04, 0x3B9), 0x1F8D to intArrayOf(0x1F05, 0x3B9),
        0x1F8E to intArrayOf(0x1F06, 0x3B9), 0x1F8F to intArrayOf(0x1F07, 0x3B9), 0x1F90 to intArrayOf(0x1F20, 0x3B9),
        0x1F91 to intArrayOf(0x1F21, 0x3B9), 0x1F92 to intArrayOf(0x1F22, 0x3B9), 0x1F93 to intArrayOf(0x1F23, 0x3B9),
        0x1F94 to intArrayOf(0x1F24, 0x3B9), 0x1F95 to intArrayOf(0x1F25, 0x3B9), 0x1F96 to intArrayOf(0x1F26, 0x3B9),
        0x1F97 to intArrayOf(0x1F27, 0x3B9), 0x1F98 to intArrayOf(0x1F20, 0x3B9), 0x1F99 to intArrayOf(0x1F21, 0x3B9),
        0x1F9A to intArrayOf(0x1F22, 0x3B9), 0x1F9B to intArrayOf(0x1F23, 0x3B9), 0x1F9C to intArrayOf(0x1F24, 0x3B9),
        0x1F9D to intArrayOf(0x1F25, 0x3B9), 0x1F9E to intArrayOf(0x1F26, 0x3B9), 0x1F9F to intArrayOf(0x1F27, 0x3B9),
        0x1FA0 to intArrayOf(0x1F60, 0x3B9), 0x1FA1 to intArrayOf(0x1F61, 0x3B9), 0x1FA2 to intArrayOf(0x1F62, 0x3B9),
        0x1FA3 to intArrayOf(0x1F63, 0x3B9), 0x1FA4 to intArrayOf(0x1F64, 0x3B9), 0x1FA5 to intArrayOf(0x1F65, 0x3B9),
        0x1FA6 to intArrayOf(0x1F66, 0x3B9), 0x1FA7 to intArrayOf(0x1F67, 0x3B9), 0x1FA8 to intArrayOf(0x1F60, 0x3B9),
        0x1FA9 to intArrayOf(0x1F61, 0x3B9), 0x1FAA to intArrayOf(0x1F62, 0x3B9), 0x1FAB to intArrayOf(0x1F63, 0x3B9),
        0x1FAC to intArrayOf(0x1F64, 0x3B9), 0x1FAD to intArrayOf(0x1F65, 0x3B9), 0x1FAE to intArrayOf(0x1F66, 0x3B9),
        0x1FAF to intArrayOf(0x1F67, 0x3B9), 0x1FB2 to intArrayOf(0x1F70, 0x3B9), 0x1FB3 to intArrayOf(0x3B1, 0x3B9),
        0x1FB4 to intArrayOf(0x3AC, 0x3B9), 0x1FB6 to intArrayOf(0x3B1, 0x342), 0x1FB7 to intArrayOf(0x3B1, 0x342, 0x3B9),
        0x1FBC to intArrayOf(0x3B1, 0x3B9), 0x1FBE to intArrayOf(0x3B9), 0x1FC2 to intArrayOf(0x1F74, 0x3B9),
        0x1FC3 to intArrayOf(0x3B7, 0x3B9), 0x1FC4 to intArrayOf(0x3AE, 0x3B9), 0x1FC6 to intArrayOf(0x3B7, 0x342),
        0x1FC7 to intArrayOf(0x3B7, 0x342, 0x3B9), 0x1FCC to intArrayOf(0x3B7, 0x3B9), 0x1FD2 to intArrayOf(0x3B9, 0x308, 0x300),
        0x1FD3 to intArrayOf(0x3B9, 0x308, 0x301), 0x1FD6 to intArrayOf(0x3B9, 0x342), 0x1FD7 to intArrayOf(0x3B9, 0x308, 0x342),
        0x1FE2 to intArrayOf(0x3C5, 0x308, 0x300), 0x1FE3 to intArrayOf(0x3C5, 0x308, 0x301), 0x1FE4 to intArrayOf(0x3C1, 0x313),
        0x1FE6 to intArrayOf(0x3C5, 0x342), 0x1FE7 to intArrayOf(0x3C5, 0x308, 0x342), 0x1FF2 to intArrayOf(0x1F7C, 0x3B9),
        0x1FF3 to intArrayOf(0x3C9, 0x3B9), 0x1FF4 to intArrayOf(0x3CE, 0x3B9), 0x1FF6 to intArrayOf(0x3C9, 0x342),
        0x1FF7 to intArrayOf(0x3C9, 0x342, 0x3B9), 0x1FFC to intArrayOf(0x3C9, 0x3B9), 0xFB00 to intArrayOf(0x66, 0x66),
        0xFB01 to intArrayOf(0x66, 0x69), 0xFB02 to intArrayOf(0x66, 0x6C), 0xFB03 to intArrayOf(0x66, 0x66, 0x69),
        0xFB04 to intArrayOf(0x66, 0x66, 0x6C), 0xFB05 to intArrayOf(0x73, 0x74), 0xFB06 to intArrayOf(0x73, 0x74),
        0xFB13 to intArrayOf(0x574, 0x576), 0xFB14 to intArrayOf(0x574, 0x565), 0xFB15 to intArrayOf(0x574, 0x56B),
        0xFB16 to intArrayOf(0x57E, 0x576), 0xFB17 to intArrayOf(0x574, 0x56D),
    )
}
