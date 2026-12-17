package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** The made-up line filter against mt.py's answers: every text of made_up_vectors.json (kind, sentences, eight
 *  screenings) and the made_up section of core_vectors.json (match key, trims, outro keys, repeated outros, replays of
 *  real decoded lines). The regex engine is this JVM's java.util.regex with the JVM flags; Android's ICU is checked by
 *  the app's emulator tests. */
class MadeUpTest {
    private val rules = Fixtures.rules
    private val core = Fixtures.core["made_up"]

    /** mt.py's said() of export_shared.py: a Russian line of 2 s unless its end is given. */
    private fun said(text: String, t: Double = 0.0, end: Double? = null) =
        TranscriptLine.speech(t, "ru", 0.9, text, end = end ?: (t + 2.0))

    @Test
    fun rulesLoad() {
        assertEquals(64, rules.digest.length)
        assertEquals(3, rules.constants.repeatTimes)
        assertEquals(LanguageRule.LOW_CONF, rules.constants.lowConf)
        assertEquals(Fixtures.core["constants"]["repeated_outro"].string, MadeUpRules.REPEATED_OUTRO)
        assertEquals(
            mapOf(MadeUpKind.ALWAYS to 36, MadeUpKind.MEDIA to 71, MadeUpKind.DOUBTFUL to 15, MadeUpKind.MEETING to 10,
                  MadeUpKind.SHORT to 13),
            rules.listSizes,
        )
        assertEquals(RegexEngine.JVM, RegexEngine.current())          // a desktop JVM, not "The Android Project"
    }

    @Test
    fun everyMadeUpVector() {
        val vectors = Fixtures.madeUpVectors.array
        assertEquals(498, vectors.size)
        val failures = ArrayList<String>()
        var cases = 0
        for (v in vectors) {
            val text = v["text"].string!!
            val kind = rules.kind(text)?.id
            if (Json.of(kind) != v["kind"]) failures.add("kind $text: $kind != ${v["kind"]}")
            val sentences = Json.of(rules.sentences(text))
            if (sentences != v["sentences"]) failures.add("sentences $text: $sentences != ${v["sentences"]}")
            val screen = v["screen"].array
            if (screen.size != 8) failures.add("screen cases $text: ${screen.size}")
            for (c in screen) {
                cases++
                val others = if (c["alone"].bool!!) emptyList() else listOf(said("Und weiter.", 2.0))
                val got = rules.screen(listOf(said(text, 0.0, c["end"].double!!)) + others, c["audio_end"].double,
                                       ScreenContext.fromId(c["context"].string)!!)[0]
                if (Json.of(got.madeUp) != c["made_up"] || Json.of(got.text) != c["text"]) {
                    failures.add("screen $text ${c.write()}: made_up ${got.madeUp}, text ${got.text}")
                }
            }
        }
        assertEquals(498 * 8, cases)
        assertNoFailures(failures)
    }

    @Test
    fun matchKey() {
        val vectors = core["match_key"].array
        assertEquals(498, vectors.size)
        assertNoFailures(vectors.mapNotNull { v ->
            val got = rules.matchKey(v["text"].string!!)
            if (got != v["key"].string) "${v["text"]}: $got" else null
        })
    }

    @Test
    fun theTurkishIIsMappedInTheMatchKey() {
        assertEquals("izlediğiniz için", rules.matchKey("İzlediğiniz için"))
        assertEquals("IZLEDIĞINIZ iÇIN", rules.matchKey("  IZLEDIĞINIZ\tİÇIN  "))
        assertEquals(rules.kind("izlediğiniz için teşekkür ederim"), rules.kind("İzlediğiniz için teşekkür ederim"))
    }

    @Test
    fun sharpSIsAPrivateUseLetterInTheMatchKey() {
        // ICU folds ß and ẞ to "ss" under CASE_INSENSITIVE; Python's re.I does not, so the key carries U+E000 for both.
        assertEquals("Tschü\uE000!", rules.matchKey("Tschüß!"))
        assertEquals("TSCHÜ\uE000", rules.matchKey("TSCHÜẞ"))
        assertEquals(null, rules.kind("Tschüß!"))
        assertEquals(MadeUpKind.SHORT, rules.kind("Tschüss!"))
        assertEquals(null, rules.kind("Laßt mir einen Daumen da!"))
        // A combining mark is not a word character in Python: the tanween after شكرا is taken by \W*.
        assertEquals(MadeUpKind.MEDIA, rules.kind("شكراً على المشاهدة"))
    }

    @Test
    fun outroKey() {
        val vectors = core["outro_key"].array
        assertEquals(498, vectors.size)
        assertNoFailures(vectors.mapNotNull { v ->
            val text = v["text"].string!!
            val key = rules.outroKey(text)
            val outro = rules.isOutro(TranscriptLine.speech(0.0, "ru", 1.0, text))
            if (key != v["key"].string || outro != v["is_outro"].bool) "$text: key $key, is_outro $outro, want ${v.write()}" else null
        })
    }

    @Test
    fun caseFoldingIsPythons() {
        // outro_key as CPython 3.13 gives it: ß and ẞ -> ss, final sigma -> sigma, Cherokee to its capitals, ΐ decomposed
        // (its marks are not word characters, so they become the trimmed space).
        fun cps(s: String) = s.codePoints().toArray()
        assertEquals("strasse strasse", rules.outroKey("STRAẞE Straße"))
        assertArrayEquals(intArrayOf(0x3C4, 0x3B5, 0x3BB, 0x3BF, 0x3C3, 0x20, 0x3C4, 0x3AD, 0x3BB, 0x3BF, 0x3C3),
                          cps(rules.outroKey("ΤΕΛΟΣ τέλος")))
        assertArrayEquals(intArrayOf(0x13A0, 0x13F0, 0x20, 0x13A0), cps(rules.outroKey("\uAB70\u13F8 \u13A0")))
        assertArrayEquals(intArrayOf(0x3B9), cps(rules.outroKey("\u0390")))
        assertArrayEquals(intArrayOf(0x3B9, 0x308, 0x301), CaseFold.fold("\u0390"))
        assertArrayEquals(intArrayOf(0x69, 0x307), CaseFold.fold("\u0130"))          // İ: its full lower case
        assertEquals("i", rules.outroKey("İ"))
    }

    @Test
    fun trimCredits() {
        val vectors = core["trim"].array
        assertEquals(26, vectors.size)
        for (v in vectors) {
            val text = v["text"].string!!
            assertEquals(v["sentence_kinds"], Json.Arr(rules.sentenceKinds(text).map { Json.of(it?.id) }), text)
            for (over in listOf(false, true)) {
                for (recording in listOf(false, true)) {
                    val key = "${if (over) "over" else "plain"}_${if (recording) "recording" else "media"}"
                    assertEquals(v["trimmed"][key].string, rules.trimCredits(text, over, recording), "$text $key")
                }
            }
        }
    }

    @Test
    fun cutLoops() {
        val vectors = core["cut_loops"].array
        assertEquals(498, vectors.size)
        var cut = 0
        assertNoFailures(vectors.mapNotNull { v ->
            val text = v["text"].string!!
            val got = rules.cutLoops(text)
            if (got != text) cut++
            when {
                got != v["cut"].string -> "$text: $got"
                rules.cutLoops(got) != got -> "cutting again: $text"
                else -> null
            }
        })
        assertTrue(cut >= 9, "$cut lines cut")
    }

    @Test
    fun aLoopIsCutToThreeCopiesAndRealRepetitionStays() {
        assertEquals("Go, go, go! …", rules.cutLoops("Go, go, go! ".repeat(3)))
        assertEquals("No, no, no, no.", rules.cutLoops("No, no, no, no."))
        assertEquals(List(7) { "la" }.joinToString(" "), rules.cutLoops(List(7) { "la" }.joinToString(" ")))
        // A copy is compared by its letters and digits, case folded; a word without any never starts one.
        assertEquals("Ich sage: STRAẞE, straße. STRAẞE, …",
                     rules.cutLoops("Ich sage: " + List(8) { "STRAẞE, straße." }.joinToString(" ")))
        assertEquals(List(12) { "—" }.joinToString(" "), rules.cutLoops(List(12) { "—" }.joinToString(" ")))
        // Python's str.split: U+001F and U+3000 split words, U+200B does not.
        assertEquals("da da da …", rules.cutLoops(List(8) { "da" }.joinToString("\u001F")))
        assertEquals(List(8) { "da" }.joinToString("\u200B"), rules.cutLoops(List(8) { "da" }.joinToString("\u200B")))
    }

    @Test
    fun aLineWithoutALetterOrDigitOrWithoutDurationIsMadeUp() {
        for (text in listOf("!", "'", "%", "?????", "\u0301", "…", "♥ ♥")) {
            assertEquals("no letter or digit", rules.madeUp(said(text), context = ScreenContext.MEDIA), text)
            assertEquals("no letter or digit", rules.madeUp(said(text), context = ScreenContext.RECORDING), text)
        }
        for (text in listOf("A", "5", "²", "Да!")) assertNull(rules.madeUp(said(text), alone = false), text)
        val vectors = core["duration"].array
        assertEquals(10, vectors.size)
        for (v in vectors) {
            val line = TranscriptLine(t = v["t"].double, end = v["end"].double, lang = "ru", conf = 0.9, text = "Да.")
            assertEquals(v["made_up"], Json.of(rules.madeUp(line, alone = false)), v.write())
        }
    }

    @Test
    fun dropRepeatedOutros() {
        val vectors = core["repeated"]["drop"].array
        assertEquals(7, vectors.size)
        for (v in vectors) {
            val lines = v["texts"].strings.mapIndexed { k, text -> said(text, k.toDouble()) }
            val (kept, dropped) = rules.dropRepeatedOutros(lines, v["left_out"].strings.map { said(it) })
            assertEquals(v["kept"], Json.Arr(kept.map { Json.of(it.text) }), v.write())
            assertEquals(v["dropped"].int, dropped, v.write())
        }
    }

    @Test
    fun markRepeatedOutrosChunkByChunk() {
        val vectors = core["repeated"]["mark"].array
        assertEquals(4, vectors.size)
        for (v in vectors) {
            val track = OutroTrack(rules)
            val chunks = v["chunks"].array
            val steps = v["steps"].array
            assertEquals(chunks.size, steps.size)
            for (k in chunks.indices) {
                val lines = chunks[k].strings.mapIndexed { j, text -> said(text, (10 * k + j).toDouble()) }
                val changed = track.add(lines)
                assertEquals(steps[k]["withdrawn"].bool, changed.isNotEmpty(), "${v.write()} step $k")
                assertEquals(steps[k]["made_up"], Json.Arr(track.lines.map { Json.of(it.madeUp) }), "${v.write()} step $k")
                assertTrue(changed.all { it < k })
            }
        }
    }

    @Test
    fun replayOfRealDecodedLines() {
        val vectors = core["replay"].array
        assertEquals(150, vectors.size)
        val failures = ArrayList<String>()
        for (v in vectors) {
            val context = ScreenContext.fromId(v["context"].string)!!
            val live = v["live"].bool!!
            val track = OutroTrack(rules)
            val done = ArrayList<List<TranscriptLine>>()
            for ((p, piece) in v["pieces"].array.withIndex()) {
                val lines = piece["lines"].array.map { r ->
                    TranscriptLine(t = r["t"].double, end = r["end"].double, lang = "x", conf = 1.0, text = r["text"].string!!,
                                   logprob = r["lp"].double, temperature = r["temp"].double, compression = r["cr"].double)
                }
                val screened = rules.screen(lines, piece["audio_end"].double, context)
                var withdrawn = false
                var out = screened
                if (live) {
                    withdrawn = track.add(screened).isNotEmpty()
                    out = track.chunks.last()
                } else {
                    done.add(screened)
                }
                val got = Json.Arr(out.map { Json.obj("text" to Json.of(it.text), "made_up" to Json.of(it.madeUp)) })
                if (got != piece["out"] || withdrawn != piece["withdrawn"].bool) {
                    failures.add("${v["run"].string} ${context.id} piece $p: ${got.write()} withdrawn $withdrawn, want " +
                                 "${piece["out"].write()} ${piece["withdrawn"]}")
                }
            }
            val (kept, made) = rules.finish(if (live) track.chunks else done, context)
            val note = if (made > 0) Transcript.madeUpNote(made) else null
            val final = v["final"]
            if (Json.Arr(kept.map { Json.of(it.text) }) != final["kept"] || made != final["made_up"].int || Json.of(note) != final["note"]) {
                failures.add("${v["run"].string} ${context.id} final: ${kept.map { it.text }} $made, want ${final.write()}")
            }
        }
        assertNoFailures(failures)
    }

    @Test
    fun screeningAgainChangesNothingAndRemovesTheEngineValues() {
        val line = said("Продолжение следует... Субтитры сделал DimaTorzok").copy(logprob = -0.2, temperature = 0.0, compression = 1.1)
        val once = rules.screen(listOf(line, said("Да.", 2.0)), 4.0, ScreenContext.RECORDING)
        assertEquals(once, rules.screen(once, 4.0, ScreenContext.RECORDING))
        assertTrue(once.all { it.logprob == null && it.temperature == null && it.compression == null })
        assertEquals("a subtitle credit", once[0].madeUp)
        assertNull(once[1].madeUp)
        assertEquals(listOf("Да."), MadeUpRules.withoutMadeUp(once).map { it.text })
    }

    @Test
    fun aHandPortedRuleThatChangedStopsTheLoad() {
        val text = Fixtures.file("made_up.json").readText(Charsets.UTF_8)
        val original = Json.parse(text) as Json.Obj
        for ((key, value) in listOf("sentence_split" to "[.!?]+\\s+", "word_char" to "\\w", "loop_split" to "re.split")) {
            val changed = Json.Obj(original.fields + (key to Json.Str(value)))
            val e = assertThrows(MadeUpException::class.java) { MadeUpRules.parse(changed.write(), RegexEngine.JVM) }
            assertEquals("rule changed: $key", e.message)
        }
    }

    @Test
    fun everyPatternCompilesWithTheAndroidFlagsToo() {
        // Android's ICU takes CASE_INSENSITIVE only; on a JVM those flags compile as well (the matching differs here, so
        // only the compiling is checked; the emulator job runs the vectors through ICU).
        val android = MadeUpRules.read(Fixtures.file("made_up.json"), RegexEngine.ANDROID)
        assertEquals(rules.listSizes, android.listSizes)
    }

    @Test
    fun compressionRatioIsZlibsAsPythonComputesIt() {
        // len(b) / len(zlib.compress(b)) of CPython 3.13.18 with zlib 1.3 for these texts.
        val cases = listOf(
            "" to 0.0,
            " Hello." to 0.4666666666666667,
            " Продолжение следует... Продолжение следует... Продолжение следует... Продолжение следует..." to 3.0943396226415096,
            " 谢谢大家。" to 0.6956521739130435,
            " a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a" to 6.153846153846154,
        )
        for ((text, want) in cases) assertEquals(want, MadeUpRules.compressionRatio(text), "\"$text\"")
        // A window's ratio: its segments' texts joined and stripped ("Hello. Thank you. Bye.").
        assertEquals(0.7333333333333333, MadeUpRules.windowCompressionRatio(listOf(" Hello.", " Thank you.", " Bye. ")))
    }
}
