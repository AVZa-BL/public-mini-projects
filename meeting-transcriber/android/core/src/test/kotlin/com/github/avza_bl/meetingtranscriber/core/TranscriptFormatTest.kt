package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** The transcript text against mt.py's answers (core_vectors.json): fmt, parse_transcript, render, round trips, notes,
 *  segment lines, translation file names. */
class TranscriptFormatTest {
    private val core = Fixtures.core

    @Test
    fun theLinePatternsAreTheOnesPortedByHand() {
        val k = core["constants"]
        assertEquals(
            """^\[(\d+):(\d\d):(\d\d)\] \[([^\]?\s]+)(\?)?\] (?:<([^<>]+)> )?""" +
                """(\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] )?(.*)$""",
            k["transcript_line"].string,
        )
        assertEquals(Doubt.MARK, k["doubt_mark"].string)
        assertEquals("""^# (?:\[(\d+):(\d\d):(\d\d)\] )?(.*)$""", k["note_line"].string)
        assertEquals(Transcript.ZWSP, k["zwsp"].string)
        assertEquals(Transcript.LOW_CONF, k["low_conf"].double)
        assertEquals(Transcript.RATE, k["rate"].int)
    }

    @Test
    fun noteTemplatesAreMtPys() {
        val t = core["constants"]["note_templates"]
        assertEquals(t["not_recognised"].string!!.replace("{s}", "6"), Transcript.notRecognisedNote(6.0))
        assertEquals(t["chunk_failed"].string!!.replace("{error}", "ValueError: bad"), Transcript.chunkFailedNote("ValueError: bad"))
        assertEquals(t["coverage"].string!!.replace("{percent}", "90").replace("{s}", "10"), Transcript.coverageNote(100.0, 10.0))
        // round() as Python rounds: 2.5 s -> 2, 3.5 s -> 4.
        assertEquals("speech not recognised for 2 s", Transcript.notRecognisedNote(2.5))
        assertEquals("speech not recognised for 4 s", Transcript.notRecognisedNote(3.5))
    }

    @Test
    fun hms() {
        val vectors = core["hms"].array
        assertEquals(12, vectors.size)
        for (v in vectors) assertEquals(v["text"].string, Transcript.hms(v["seconds"].double!!), "$v")
    }

    @Test
    fun fmt() {
        val vectors = core["fmt"].array
        assertEquals(25, vectors.size)
        val failures = vectors.mapNotNull { v ->
            val got = Transcript.format(lineFrom(v["line"]), v["text"].string)
            if (got != v["out"].string) "$v: got $got" else null
        }
        assertNoFailures(failures)
    }

    @Test
    fun parseTranscript() {
        val vectors = core["parse_transcript"].array
        assertEquals(7, vectors.size)
        for (v in vectors) {
            assertEquals(v["lines"], Json.Arr(Transcript.parse(v["text"].string!!).map(::pyDict)), v["text"].string)
        }
    }

    @Test
    fun render() {
        val vectors = core["render"].array
        assertEquals(2, vectors.size)
        for (v in vectors) {
            val lines = v["lines"].array.map(::lineFrom)
            val texts = if (v["texts"].isNull) null else v["texts"].array.map { it.string }
            assertEquals(v["out"].string, Transcript.render(lines, texts), "$v")
        }
        // zip(lines, texts or [None] * n): an empty list of texts writes the lines' own texts, as None does.
        val one = listOf(TranscriptLine.speech(1.0, "en", 0.9, "own"))
        assertEquals("[00:00:01] [en] own\n", Transcript.render(one, emptyList()))
        assertEquals("\n", Transcript.render(emptyList()))
    }

    @Test
    fun roundTripVectorsComeBackByteForByte() {
        val vectors = core["round_trip"].array
        assertEquals(3, vectors.size)
        for (v in vectors) {
            val text = v["text"].string!!
            assertArrayEquals(text.toByteArray(Charsets.UTF_8), Transcript.render(Transcript.parse(text)).toByteArray(Charsets.UTF_8))
        }
    }

    @Test
    fun roundTripOfPhoneLines() {
        // What the phone writes: an untimed engine note, the microphone note, a guess, a ZWSP line, Chinese, over 100 h, a
        // pause with its cause, the made-up note.
        val lines = listOf(
            TranscriptLine.note(Transcript.engineNote("Pixel 9", "ggml-base-q5_1.bin", "whisper.cpp 1.9.6"), null),
            TranscriptLine.note(Transcript.micSourceNote("UNPROCESSED"), 0.0),
            TranscriptLine.speech(4.12, "en", 0.98, "Let's start.", end = 8.9),
            TranscriptLine.speech(9.4, "de", 0.41, "Danke."),
            TranscriptLine.speech(10.0, "fr", 0.91, "Bonjour.", guess = true),
            TranscriptLine.speech(12.0, "en", 0.9, "<laughs> fine"),
            TranscriptLine.speech(15.0, "zh", 0.8, "谢谢大家。"),
        ) + Transcript.headerNotes(listOf(Transcript.pauseNote(1200.0, 125.0, PauseReason.PHONE_CALL))) + listOf(
            TranscriptLine.speech(360_001.7, "ru", 0.88, "Хорошо."),
            TranscriptLine.note(Transcript.madeUpNote(3), null),
        )
        val text = Transcript.render(lines)
        assertEquals(
            """
            # Transcribed on the phone (Pixel 9) with ggml-base-q5_1.bin, whisper.cpp 1.9.6
            # [00:00:00] Microphone source: UNPROCESSED
            [00:00:04] [en] Let's start.
            [00:00:09] [de?] Danke.
            [00:00:10] [fr?] Bonjour.
            [00:00:12] [en] ${"\u200B"}<laughs> fine
            [00:00:15] [zh] 谢谢大家。
            # [00:20:00] Paused here for 2 min 5 s (phone call)
            [100:00:01] [ru] Хорошо.
            # 3 lines that Whisper makes up on noise (subtitle credits, outros said again and again) were left out

            """.trimIndent(),
            text,
        )
        val again = Transcript.parse(text)
        assertArrayEquals(text.toByteArray(Charsets.UTF_8), Transcript.render(again).toByteArray(Charsets.UTF_8))
        assertEquals("<laughs> fine", again[5].text)                  // the ZWSP is read back off
        assertNull(again[5].speaker)
        assertEquals(0.0, again[3].conf)                               // [de?]
        assertEquals(1200.0, again[7].t)
    }

    @Test
    fun transcriptJsonLinesRoundTrip() {
        val lines = listOf(
            TranscriptLine.note("Transcribed on the phone", null),
            TranscriptLine.note("Paused here for 2 s", 65.0),
            TranscriptLine.speech(4.12, "en", 0.98, "Let's start with the budget.", end = 8.9),
            TranscriptLine.speech(9.4, "de", 0.41, "Danke, das passt.", end = 14.0, guess = true),
        )
        val text = Json.Arr(lines.map { it.toJson() }).write()
        val raw = Json.parse(text).array
        assertEquals(lines, raw.map(TranscriptLine::fromJson))
        assertEquals(Json.obj("t" to Json.Null, "note" to Json.Str("Transcribed on the phone")), raw[0])
        assertEquals(
            Json.obj("t" to Json.Num(4.12), "end" to Json.Num(8.9), "lang" to Json.Str("en"), "conf" to Json.Num(0.98),
                     "text" to Json.Str("Let's start with the budget.")),
            raw[2],
        )
        assertEquals(Json.Bool(true), raw[3]["guess"])
        assertTrue(raw[2]["guess"].isNull)                             // only when true
    }

    @Test
    fun pauseNote() {
        val vectors = core["pause_note"].array
        assertEquals(9, vectors.size)
        for (v in vectors) {
            assertEquals(v["note"].string, Transcript.pauseNote(v["recorded_s"].double!!, v["paused_s"].double!!), "$v")
        }
        assertEquals("[00:20:00] Paused here for 2 min 5 s (another app took the microphone)",
                     Transcript.pauseNote(1200.0, 125.0, PauseReason.OTHER_APP))
    }

    @Test
    fun madeUpNote() {
        val vectors = core["made_up_note"].array
        assertEquals(5, vectors.size)
        for (v in vectors) assertEquals(v["note"].string, Transcript.madeUpNote(v["count"].int!!, v["track"].int), "$v")
    }

    @Test
    fun headerNotes() {
        val vectors = core["header_notes"].array
        assertEquals(4, vectors.size)
        for (v in vectors) assertEquals(v["lines"], Json.Arr(Transcript.headerNotes(v["notes"].strings).map(::pyDict)), "$v")
        assertEquals(listOf(TranscriptLine.note("The recording stopped here: the app was closed", 3725.0)),
                     Transcript.headerNotes(listOf(Transcript.appClosedNote(3725.9))))
    }

    @Test
    fun segmentLines() {
        val vectors = core["segment_lines"].array
        assertEquals(5, vectors.size)
        for (v in vectors) {
            val segments = v["segs"].array.map {
                DecodedSegment(it["start"].double!!, it["end"].double!!, it["text"].string!!, it["logprob"].double,
                               it["temp"].double, it["cr"].double)
            }
            val got = Transcript.segmentLines(segments, v["a"].long!!, v["lang"].string!!, v["conf"].double!!,
                                              v["guess"].bool!!, v["speaker"].string)
            assertEquals(v["lines"], Json.Arr(got.map(::pyDict)), "$v")
        }
    }

    @Test
    fun translationFileNames() {
        val vectors = core["translation_file_name"].array
        assertEquals(133, vectors.size)
        val failures = vectors.mapNotNull { v ->
            val got = Transcript.translationFileName(v["stem"].string!!, v["language"].string!!)
            if (got != v["name"].string) "$v: got $got" else null
        }
        assertNoFailures(failures)
    }

    @Test
    fun inTimeOrderKeepsTheOrderOfOneSecondAndPutsUntimedNotesFirst() {
        val lines = listOf(
            TranscriptLine.speech(5.0, "en", 1.0, "b"),
            TranscriptLine.note("at 5", 5.0),
            TranscriptLine.note("untimed", null),
            TranscriptLine.speech(1.0, "en", 1.0, "a"),
        )
        assertEquals(listOf("untimed", "a", "b", "at 5"), Transcript.inTimeOrder(lines).map { it.text ?: it.note })
    }

    @Test
    fun pythonRounding() {
        // Python's round(x, n), the answers of CPython 3.13: the exact binary value decides, a tie goes to the even digit.
        val cases = listOf(
            Triple(0.495, 2, 0.49), Triple(0.125, 2, 0.12), Triple(0.135, 2, 0.14), Triple(0.15, 1, 0.1),
            Triple(0.45, 1, 0.5), Triple(0.25, 1, 0.2), Triple(2.675, 2, 2.67), Triple(0.005, 2, 0.01),
            Triple(-0.125, 2, -0.12), Triple(3600.05, 1, 3600.1), Triple(1e-30, 2, 0.0), Triple(61.04, 1, 61.0),
            Triple(62.96, 1, 63.0), Triple(1.0, 2, 1.0), Triple(0.0, 2, 0.0),
        )
        for ((x, digits, want) in cases) assertEquals(want, PyText.round(x, digits), "round($x, $digits)")
        assertEquals(-0.0, PyText.round(-0.001, 2))
        assertEquals((-0.0).toRawBits(), PyText.round(-0.001, 2).toRawBits())
        assertEquals(2, PyText.roundToLong(2.5))
        assertEquals(4, PyText.roundToLong(3.5))
        assertEquals(0, PyText.roundToLong(-0.5))
        for ((x, want) in listOf(0.15 to 0.1, 0.45 to 0.5, 48800.0 / 16000 to 3.0, 1.25 to 1.2, 2.35 to 2.4, 7200.05 to 7200.1)) {
            assertEquals(want, Transcript.lineTime(x), "round($x, 1)")
        }
    }

    @Test
    fun pythonSplitLinesAndStrip() {
        assertEquals(listOf("a", "b", "c", "d", "", "e"), PyText.splitLines("a\r\nb\rc\u2028d\n\ne\n"))
        assertEquals(emptyList<String>(), PyText.splitLines(""))
        assertEquals("x", PyText.strip("\u3000\u0085 x \u001F"))
        assertEquals("\u200Bx", PyText.strip("\u200Bx"))                // U+200B is not white space for Python
        assertTrue(PyText.isWord('_'.code) && PyText.isWord('٣'.code) && PyText.isWord('½'.code) && PyText.isWord('Ⅻ'.code))
        assertTrue(!PyText.isWord(0x301) && !PyText.isWord('-'.code) && !PyText.isWord(0x200D))   // marks and joiners are not
        assertEquals(3, PyText.digit('٣'.code))
        assertNull(PyText.digit('½'.code))
    }

    @Test
    fun aTimeInOtherDecimalDigitsIsReadAsPythonReadsIt() {
        // \d is any decimal digit: Arabic-Indic digits are a time too.
        val line = Transcript.parse("[٠٠:٠١:٠٥] [ar] مرحبا")[0]
        assertEquals(65.0, line.t)
        assertEquals("ar", line.lang)
    }
}
