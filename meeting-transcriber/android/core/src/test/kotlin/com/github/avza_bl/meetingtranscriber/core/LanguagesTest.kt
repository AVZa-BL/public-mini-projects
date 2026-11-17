package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** languages.json and the language choice against mt.py's answers (core_vectors.json): choose_language, best_allowed,
 *  runner_up, decode_unit. */
class LanguagesTest {
    private val core = Fixtures.core
    private val table = LanguageTable.read(Fixtures.file("languages.json"))

    @Test
    fun languagesJsonHasWhispersHundred() {
        assertEquals(100, table.languages.size)
        assertEquals(100, table.languages.map { it.code }.toSet().size)
        assertEquals(100, table.languages.map { it.name }.toSet().size)
        for (code in listOf("en", "yue", "haw", "jw")) assertNotNull(table.nameOf(code), code)
        assertEquals(Language("en", "English"), table.languages.first())
        assertEquals("en", table.codeOf("English"))
        assertEquals(LanguageRule.LOW_CONF, table.lowConf)
        assertEquals(LanguageRule.UNLISTED_CONF, table.unlistedConf)
        assertEquals(LanguageRule.LOW_CONF, core["constants"]["low_conf"].double)
        assertEquals(LanguageRule.UNLISTED_CONF, core["constants"]["unlisted_conf"].double)
        assertEquals(LanguageRule.UNLISTED_SURE, core["constants"]["unlisted_sure"].double)
    }

    @Test
    fun theTranslationFileNameOfEveryLanguageIsInTheVectors() {
        val names = core["translation_file_name"].array.filter { it["stem"].string == "recording" }.mapNotNull { it["language"].string }
        for (language in table.languages) assertTrue(language.name in names, language.name)
    }

    @Test
    fun chooseLanguage() {
        val vectors = core["choose_language"].array
        assertEquals(144, vectors.size)
        for (v in vectors) {
            val got = LanguageRule.choose(probabilities(v["probs"]), v["allowed"].strings)
            assertEquals(LanguageChoice(v["lang"].string!!, v["conf"].double!!, v["guess"].bool!!), got, "$v")
        }
    }

    @Test
    fun bestAllowed() {
        val vectors = core["best_allowed"].array
        assertEquals(128, vectors.size)
        for (v in vectors) {
            val got = LanguageRule.bestAllowed(probabilities(v["probs"]), v["allowed"].strings)
            assertEquals(v["lang"].string, got?.first, "$v")
            assertEquals(v["conf"].double, got?.second, "$v")
        }
        assertNull(LanguageRule.bestAllowed(listOf(LanguageProbability("en", 0.9)), emptyList()))
    }

    @Test
    fun runnerUp() {
        val vectors = core["runner_up"].array
        assertEquals(108, vectors.size)
        for (v in vectors) {
            assertEquals(v["result"].string, LanguageRule.runnerUp(probabilities(v["probs"]), v["allowed"].strings, v["lang"].string!!), "$v")
        }
    }

    @Test
    fun decodeUnit() {
        val vectors = core["decode_unit"].array
        assertEquals(25, vectors.size)
        for (v in vectors) {
            val logprob = v["logprob"].obj.mapValues { it.value.double!! }
            val decoded = ArrayList<String>()
            val (segments, choice) = LanguageRule.decodeUnit(probabilities(v["probs"]), v["allowed"].strings, v["forced"].string) { lang ->
                decoded.add(lang)
                logprob[lang]?.let { listOf(DecodedSegment(0.0, 0.0, lang, logprob = it)) } ?: emptyList()
            }
            assertEquals(v["decoded"].strings, decoded, "$v")
            assertEquals(LanguageChoice(v["lang"].string!!, v["conf"].double!!, v["guess"].bool!!), choice, "$v")
            assertEquals(if (logprob[choice.lang] == null) null else choice.lang, segments.firstOrNull()?.text, "$v")
        }
    }

    @Test
    fun whisperCppProbabilitiesComeBestFirstInWhispersOrderOnATie() {
        val probs = LanguageRule.probabilities(listOf("en", "zh", "de", "es"), floatArrayOf(0.25f, 0.05f, 0.25f, 0.45f))
        assertEquals(listOf("es", "en", "de", "zh"), probs.map { it.code })
        assertEquals(LanguageChoice("es", 0.45, false), LanguageRule.choose(probs, emptyList()))
    }
}
