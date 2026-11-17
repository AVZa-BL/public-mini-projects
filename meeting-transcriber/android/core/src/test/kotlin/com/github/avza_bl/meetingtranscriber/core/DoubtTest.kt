package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** The signs that Whisper may have made a line up, against mt.py's answers (core_vectors.json "doubt", "doubt_note",
 *  made_up "looped" and "letters", and the constants), and the mark they give a line in the files. */
class DoubtTest {
    private val rules = Fixtures.rules
    private val core = Fixtures.core

    private fun said(t: Double, end: Double?, text: String) = TranscriptLine.speech(t, "en", 0.9, text, end = end)

    @Test
    fun theConstantsAreMtPys() {
        val k = core["constants"]
        assertEquals(k["doubt_signs"].array.map { it[0].string!! to it[1].int!! }, Doubt.WEIGHTS)
        assertEquals(k["doubt_strength"].int, Doubt.STRENGTH)
        assertEquals(k["doubt_mark"].string, Doubt.MARK)
        assertEquals(k["fast_lps"].double, Doubt.FAST_LPS)
        assertEquals(k["quick_lps"].double, Doubt.QUICK_LPS)
        assertEquals(k["speed_min_s"].double, Doubt.SPEED_MIN_S)
        assertEquals(k["copy_s"].double, Doubt.COPY_S)
        assertEquals(k["repeat_s"].double, Doubt.REPEAT_S)
        assertEquals(k["repeat_times"].int, Doubt.REPEAT_TIMES)
        assertTrue(Doubt.WEIGHTS.map { it.first }.containsAll(Doubt.TEXT_SIGNS))
    }

    @Test
    fun loopsAreMtPys() {
        val vectors = core["made_up"]["looped"].array
        assertEquals(516, vectors.size)                                // the corpus and 16 edges
        assertTrue(vectors.count { it["looped"].bool!! } >= 30)
        assertNoFailures(vectors.mapNotNull { v ->
            val text = v["text"].string!!
            if (Doubt.looped(rules, text) != v["looped"].bool) "$text: ${Doubt.looped(rules, text)}" else null
        })
    }

    @Test
    fun lettersAreMtPys() {
        val vectors = core["made_up"]["letters"].array
        assertEquals(500, vectors.size)
        assertNoFailures(vectors.mapNotNull { v ->
            val text = v["text"].string!!
            if (Doubt.letters(text) != v["letters"].double) "$text: ${Doubt.letters(text)}" else null
        })
        assertEquals(2.5 * 4 + 3, Doubt.letters("谢谢ありabc 12!"))
    }

    @Test
    fun marksAreMtPys() {
        val vectors = core["doubt"].array
        assertEquals(12, vectors.size)
        val failures = ArrayList<String>()
        val seen = HashSet<String>()
        var doubtful = 0
        for (v in vectors) {
            val lines = v["lines"].array.map { said(it["t"].double!!, it["end"].double, it["text"].string!!) }
            val got = Doubt.mark(rules, lines)
            for ((k, want) in v["out"].array.withIndex()) {
                val signs = want["doubt"].strings
                if (got[k].doubt != signs || got[k].doubtful != want["doubtful"].bool) {
                    failures.add("${v["lines"]} line $k: ${got[k].doubt} ${got[k].doubtful}, want $want")
                }
                seen.addAll(signs)
                if (got[k].doubtful) doubtful++
            }
        }
        assertNoFailures(failures)
        assertEquals(Doubt.TEXT_SIGNS, seen)                           // every sign the phone works out is tested
        assertTrue(doubtful > 0)
    }

    @Test
    fun theNoteIsMtPys() {
        val vectors = core["doubt_note"].array
        assertEquals(4, vectors.size)
        for (v in vectors) {
            val track = if (v["track"].isNull) null else v["track"].int
            assertEquals(v["note"].string, Transcript.doubtNote(v["count"].int!!, track), "$v")
        }
    }

    @Test
    fun otherSignsStayAndMadeUpLinesNotesAndUntimedLinesArePassedOver() {
        val lines = listOf(
            said(0.0, 2.0, "We meet on Monday then.").copy(doubt = listOf("quick", "no-speech", "lang-island")),
            TranscriptLine.note("a note", 1.0),
            said(2.0, 4.0, "We meet on Monday then.").copy(madeUp = "a test"),
            said(4.0, 6.0, "We meet on Monday then."),
            TranscriptLine(t = null, text = "We meet on Monday then."),
        )
        val got = Doubt.mark(rules, lines)
        assertEquals(listOf("no-speech", "lang-island"), got[0].doubt)   // the Mac's signs stay; quick is worked out again
        assertTrue(got[0].doubtful)
        assertEquals(lines[1], got[1])
        assertEquals(lines[2], got[2])
        assertEquals(listOf("copy"), got[3].doubt)                      // the copy of line 0: the made-up line is skipped
        assertFalse(got[3].doubtful)
        assertEquals(lines[4], got[4])
        assertEquals(got, Doubt.mark(rules, got))                       // marking again changes nothing
    }

    @Test
    fun linesAreTakenInTimeOrderAndKeepTheirPlace() {
        val lines = listOf(said(30.0, 31.0, "And that is all."), said(3.0, 5.0, "Thank you all."), said(0.0, 2.0, "Thank you all."))
        val got = Doubt.mark(rules, lines)
        assertEquals(listOf(emptyList(), listOf("copy"), emptyList<String>()), got.map { it.doubt })
    }

    @Test
    fun aDoubtfulLineIsMarkedInTheFileAndReadBack() {
        val line = said(7.0, 9.0, "Спасибо.").copy(speaker = "Them", doubt = listOf("copy", "repeated"), doubtful = true)
        assertEquals("[00:00:07] [en] <Them> [doubtful: copy, repeated] Спасибо.", Transcript.format(line))
        assertEquals("[00:00:07] [en] <Them> [doubtful: copy, repeated] Thanks.", Transcript.format(line, "Thanks."))
        assertEquals("[00:00:07] [en] fine", Transcript.format(said(7.0, 9.0, "fine").copy(doubt = listOf("quick"))))
        val back = Transcript.parse(Transcript.render(listOf(line))).single()
        assertEquals(listOf("copy", "repeated"), back.doubt)
        assertTrue(back.doubtful)
        assertEquals("Спасибо.", back.text)
        assertEquals("Them", back.speaker)
        for ((text, doubtful) in listOf("[doubtful: loop] is what I said" to false, "<laughs> fine" to true,
                                        "[doubtful] twice" to true, "[doubtful] once" to false)) {
            val l = said(1.0, 2.0, text).copy(doubt = if (doubtful) listOf("no-speech") else emptyList(), doubtful = doubtful)
            val again = Transcript.parse(Transcript.render(listOf(l))).single()
            assertEquals(text, again.text, text)
            assertEquals(doubtful, again.doubtful, text)
        }
        val odd = Transcript.parse("[00:00:01] [en] [doubtful: Loop] a\n[00:00:02] [en] [doubtful:loop] b\n[00:00:03] [en] [doubtful] \n")
        assertEquals(listOf("[doubtful: Loop] a", "[doubtful:loop] b", "[doubtful]"), odd.map { it.text })
        assertFalse(odd.any { it.doubtful })
    }

    @Test
    fun theJsonKeysAreWrittenOnlyWhenSet() {
        val line = said(1.0, 2.0, "x").copy(doubt = listOf("loop", "quick"), doubtful = true)
        val json = line.toJson()
        assertEquals(Json.of(listOf("loop", "quick")), json["doubt"])
        assertEquals(Json.Bool(true), json["doubtful"])
        assertEquals(line, TranscriptLine.fromJson(Json.parse(json.write())))
        val plain = said(1.0, 2.0, "x").copy(doubt = listOf("quick")).toJson()
        assertTrue(plain["doubtful"].isNull)
        assertTrue(said(1.0, 2.0, "x").toJson()["doubt"].isNull)
    }
}
