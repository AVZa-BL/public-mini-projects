package com.github.avza_bl.meetingtranscriber

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.github.avza_bl.meetingtranscriber.core.Json
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.RegexEngine
import com.github.avza_bl.meetingtranscriber.core.ScreenContext
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.util.regex.Pattern
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The made-up line filter through Android's own java.util.regex (ICU) with CASE_INSENSITIVE only (spec 3.6): every
 * text of made_up_vectors.json (its kind, its sentences and the eight screenings mt.py answered) and the match keys and
 * outro keys of core_vectors.json. The JVM tests of the core run the same vectors on a desktop JVM; this is the
 * authoritative run for the phone.
 */
@RunWith(AndroidJUnit4::class)
class IcuParityTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val tests = InstrumentationRegistry.getInstrumentation().context

    private fun appAsset(path: String) = app.assets.open(path).use { it.readBytes().toString(Charsets.UTF_8) }
    private fun testAsset(path: String) = tests.assets.open(path).use { it.readBytes().toString(Charsets.UTF_8) }

    private val rules by lazy { MadeUpRules.parse(appAsset("shared/made_up.json")) }

    private fun said(text: String, t: Double = 0.0, end: Double? = null) =
        TranscriptLine.speech(t, "ru", 0.9, text, end = end ?: (t + 2.0))

    @Test
    fun theEngineIsAndroidsWithCaseInsensitiveOnly() {
        assertEquals(RegexEngine.ANDROID, RegexEngine.current())
        assertEquals(RegexEngine.ANDROID, rules.engine)
        assertEquals(0, RegexEngine.ANDROID.listFlags and Pattern.UNICODE_CHARACTER_CLASS)
        // Android documents UNICODE_CHARACTER_CLASS as not supported; the app never passes it. Whether this ICU
        // accepts it anyway is printed for the record, not required.
        val accepted = runCatching { Pattern.compile("\\w+", Pattern.CASE_INSENSITIVE or Pattern.UNICODE_CHARACTER_CLASS) }.isSuccess
        println("UNICODE_CHARACTER_CLASS accepted by this ICU: $accepted")
    }

    @Test
    fun everyMadeUpVector() {
        val vectors = Json.parse(testAsset("shared/made_up_vectors.json")).array
        assertEquals(419, vectors.size)
        val failures = ArrayList<String>()
        var cases = 0
        for (v in vectors) {
            val text = v["text"].string!!
            val kind = rules.kind(text)?.id
            if (Json.of(kind) != v["kind"]) failures.add("kind $text: $kind != ${v["kind"]}")
            val sentences = Json.of(rules.sentences(text))
            if (sentences != v["sentences"]) failures.add("sentences $text: $sentences != ${v["sentences"]}")
            for (c in v["screen"].array) {
                cases++
                val others = if (c["alone"].bool!!) emptyList() else listOf(said("Und weiter.", 2.0))
                val got = rules.screen(listOf(said(text, 0.0, c["end"].double!!)) + others, c["audio_end"].double,
                                       ScreenContext.fromId(c["context"].string)!!)[0]
                if (Json.of(got.madeUp) != c["made_up"] || Json.of(got.text) != c["text"]) {
                    failures.add("screen $text ${c.write()}: made_up ${got.madeUp}, text ${got.text}")
                }
            }
        }
        assertEquals(419 * 8, cases)
        assertTrue("${failures.size} differences:\n" + failures.take(20).joinToString("\n"), failures.isEmpty())
    }

    @Test
    fun matchAndOutroKeys() {
        val core = Json.parse(testAsset("shared/core_vectors.json"))["made_up"]
        val failures = ArrayList<String>()
        for (v in core["match_key"].array) {
            val got = rules.matchKey(v["text"].string!!)
            if (got != v["key"].string) failures.add("match key ${v["text"]}: $got")
        }
        for (v in core["outro_key"].array) {
            val text = v["text"].string!!
            val key = rules.outroKey(text)
            val outro = rules.isOutro(TranscriptLine.speech(0.0, "ru", 1.0, text))
            if (key != v["key"].string || outro != v["is_outro"].bool) failures.add("outro $text: $key $outro")
        }
        assertTrue("${failures.size} differences:\n" + failures.take(20).joinToString("\n"), failures.isEmpty())
    }
}
